//! owo — like `tree` but dumps every file's content to a single Markdown file. pretty good if you dont have claude code and poor like me also you kinda wanna keep a snapshot without git if you know what i mean :).
//!
//! Architecture overview
//! =====================
//!   main()
//!     ├─ parseArgs()            CLI argument parsing (arena-owned strings)
//!     ├─ walker.collectFiles()  directory walk + multi-filter pipeline
//!     │    └─ sort paths        deterministic, diff-friendly output
//!     ├─ Thread.Pool            parallel file reads (lock-free per-slot writes)
//!     └─ writeOutput()          sequential Markdown assembly + single write

const std = @import("std");
const walker = @import("walker.zig");

const VERSION = "0.1.0";

// ---------------------------------------------------------------------------
// CLI argument parsing
// ---------------------------------------------------------------------------

const HELP =
    \\USAGE:
    \\    owo [OPTIONS] [PATH]
    \\
    \\EXAMPLES:
    \\    owo -o context.md
    \\    owo -I "node_modules|logs" -w -o output.md ./src
    \\    owo --help
    \\
    \\FLAGS:
    \\    -w, --with-dotfiles      Include hidden files and directories
    \\    -h, --help               Print help information
    \\    -V, --version            Print version information
    \\
    \\OPTIONS:
    \\    -I, --ignore <PATTERNS>  Pipe-separated glob patterns to ignore
    \\                             [default: obj|bin|build|dist|.git|.env|.env.*]
    \\    -o, --output <FILE>      Output file (required)
    \\    -j, --jobs <N>           Parallel reader threads [default: CPU count]
    \\
    \\ARGS:
    \\    <PATH>                   Directory to traverse [default: .]
    \\
;

const Args = struct {
    ignore_patterns: []const []const u8,
    output_file: []const u8,
    with_dotfiles: bool,
    directory: []const u8,
    jobs: ?u32,
    // Arena that owns all string memory; freed via deinit().
    _arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *Args) void {
        self._arena.deinit();
    }
};

fn parseArgs(backing: std.mem.Allocator) !Args {
    var arena = std.heap.ArenaAllocator.init(backing);
    errdefer arena.deinit();
    const a = arena.allocator();

    var argv = try std.process.argsWithAllocator(a);
    defer argv.deinit();
    _ = argv.next(); // skip program name

    var ignore_str: []const u8 = "obj|bin|build|dist|.git|.env|.env.*";
    var output_file: ?[]const u8 = null;
    var with_dotfiles = false;
    var directory: []const u8 = ".";
    var jobs: ?u32 = null;

    while (argv.next()) |arg| {
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            std.fs.File.stdout().writeAll(HELP) catch {};
            std.process.exit(0);
        } else if (std.mem.eql(u8, arg, "-V") or std.mem.eql(u8, arg, "--version")) {
            std.debug.print("owo {s}\n", .{VERSION});
            std.process.exit(0);
        } else if (std.mem.eql(u8, arg, "-w") or std.mem.eql(u8, arg, "--with-dotfiles")) {
            with_dotfiles = true;
        } else if (std.mem.eql(u8, arg, "-I") or std.mem.eql(u8, arg, "--ignore")) {
            ignore_str = argv.next() orelse fatal("error: -I/--ignore requires a value\n");
        } else if (std.mem.eql(u8, arg, "-o") or std.mem.eql(u8, arg, "--output")) {
            output_file = argv.next() orelse fatal("error: -o/--output requires a value\n");
        } else if (std.mem.eql(u8, arg, "-j") or std.mem.eql(u8, arg, "--jobs")) {
            const val = argv.next() orelse fatal("error: -j/--jobs requires a value\n");
            jobs = std.fmt.parseInt(u32, val, 10) catch fatal("error: --jobs must be a positive integer\n");
        } else if (!std.mem.startsWith(u8, arg, "-")) {
            directory = try a.dupe(u8, arg);
        } else {
            std.debug.print("error: unknown flag '{s}'\n\n", .{arg});
            std.fs.File.stdout().writeAll(HELP) catch {};
            std.process.exit(1);
        }
    }

    const out = output_file orelse {
        std.debug.print("error: --output / -o is required\n\n", .{});
        std.fs.File.stdout().writeAll(HELP) catch {};
        std.process.exit(1);
    };

    // Split the ignore string into individual patterns (all arena-owned).
    var patterns = std.ArrayList([]const u8).empty;
    var it = std.mem.splitScalar(u8, ignore_str, '|');
    while (it.next()) |raw| {
        const p = std.mem.trim(u8, raw, " \t");
        if (p.len > 0) try patterns.append(a, p);
    }

    return Args{
        .ignore_patterns = try patterns.toOwnedSlice(a),
        .output_file = out,
        .with_dotfiles = with_dotfiles,
        .directory = directory,
        .jobs = jobs,
        ._arena = arena,
    };
}

// ---------------------------------------------------------------------------
// File reading
// ---------------------------------------------------------------------------

/// Cap individual file reads at 256 MiB to avoid exhausting memory on huge files.
const MAX_FILE_BYTES: usize = 256 * 1024 * 1024;

const FileResult = struct {
    /// Content string allocated with `std.heap.page_allocator` (thread-safe).
    /// Freed by the main thread after writeOutput().
    content: []const u8,
    is_binary: bool,
};

/// Worker function.  Reads the file at `path` (relative to cwd) and stores
/// the result in `results[idx]`.  Uses page_allocator, which is thread-safe.
fn readFileWorker(path: []const u8, results: []?FileResult, idx: usize) void {
    const alloc = std.heap.page_allocator;

    const bytes = blk: {
        const f = std.fs.cwd().openFile(path, .{}) catch return;
        defer f.close();
        break :blk f.readToEndAlloc(alloc, MAX_FILE_BYTES) catch return;
    };

    if (std.unicode.utf8ValidateSlice(bytes)) {
        results[idx] = .{ .content = bytes, .is_binary = false };
    } else {
        const size = bytes.len;
        alloc.free(bytes);
        const msg = std.fmt.allocPrint(alloc, "[Binary file: {d} bytes]", .{size}) catch return;
        results[idx] = .{ .content = msg, .is_binary = true };
    }
}

// ---------------------------------------------------------------------------
// Markdown output
// ---------------------------------------------------------------------------

/// Map a file path to a Markdown fenced-code language tag.
fn langTag(path: []const u8) []const u8 {
    // Check extensionless well-known filenames first.
    const base = std.fs.path.basename(path);
    if (std.mem.eql(u8, base, "Dockerfile") or
        std.mem.eql(u8, base, "dockerfile")) return "dockerfile";
    if (std.mem.eql(u8, base, "Makefile") or
        std.mem.eql(u8, base, "makefile") or
        std.mem.eql(u8, base, "GNUmakefile")) return "makefile";

    const ext = std.fs.path.extension(path);
    if (ext.len < 2) return ""; // no extension
    const e = ext[1..]; // strip leading dot

    const map = .{
        .{ "zig", "zig" },    .{ "zon", "zig" },
        .{ "rs", "rust" },    .{ "c", "c" },
        .{ "h", "c" },        .{ "cpp", "cpp" },
        .{ "cc", "cpp" },     .{ "cxx", "cpp" },
        .{ "hpp", "cpp" },    .{ "go", "go" },
        .{ "py", "python" },  .{ "js", "javascript" },
        .{ "ts", "typescript" }, .{ "jsx", "jsx" },
        .{ "tsx", "tsx" },    .{ "json", "json" },
        .{ "toml", "toml" },  .{ "yaml", "yaml" },
        .{ "yml", "yaml" },   .{ "md", "markdown" },
        .{ "sh", "sh" },      .{ "bash", "bash" },
        .{ "zsh", "sh" },     .{ "fish", "fish" },
        .{ "sql", "sql" },    .{ "html", "html" },
        .{ "css", "css" },    .{ "scss", "scss" },
        .{ "sass", "sass" },  .{ "xml", "xml" },
        .{ "java", "java" },  .{ "kt", "kotlin" },
        .{ "swift", "swift" }, .{ "rb", "ruby" },
        .{ "php", "php" },    .{ "lua", "lua" },
        .{ "r", "r" },        .{ "ex", "elixir" },
        .{ "exs", "elixir" }, .{ "erl", "erlang" },
        .{ "hs", "haskell" }, .{ "ml", "ocaml" },
        .{ "fs", "fsharp" },  .{ "cs", "csharp" },
        .{ "dart", "dart" },  .{ "vim", "vim" },
        .{ "tf", "hcl" },     .{ "lock", "" },
        .{ "env", "" },
    };

    inline for (map) |pair| {
        if (std.mem.eql(u8, e, pair[0])) return pair[1];
    }
    return e; // fall back to raw extension
}

fn writeOutput(
    allocator: std.mem.Allocator,
    paths: []const []const u8,
    results: []const ?FileResult,
    output_path: []const u8,
) !void {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    const w = buf.writer(allocator);

    for (paths, results) |path, result_opt| {
        const result = result_opt orelse continue;
        const tag = langTag(path);
        try w.print("\n## File: `{s}`\n```{s}\n", .{ path, tag });
        try w.writeAll(std.mem.trimRight(u8, result.content, " \t\r\n"));
        try w.writeAll("\n```\n");
    }

    const out = try std.fs.cwd().createFile(output_path, .{});
    defer out.close();
    try out.writeAll(buf.items);
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

fn fatal(msg: []const u8) noreturn {
    std.debug.print("{s}", .{msg});
    std.process.exit(1);
}

fn pathLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

// ---------------------------------------------------------------------------
// Entry point
// ---------------------------------------------------------------------------

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    // ── 1. Parse arguments ─────────────────────────────────────────────────
    var args = try parseArgs(allocator);
    defer args.deinit();

    // ── 2. Collect file paths (with all filters applied) ───────────────────
    const file_paths = try walker.collectFiles(allocator, .{
        .ignore_patterns = args.ignore_patterns,
        .with_dotfiles = args.with_dotfiles,
        .root = args.directory,
    });
    defer {
        for (file_paths) |p| allocator.free(p);
        allocator.free(file_paths);
    }

    if (file_paths.len == 0) {
        std.debug.print("warning: no files found under '{s}'\n", .{args.directory});
    }

    // ── 3. Sort for deterministic, diff-friendly output ────────────────────
    const sorted = try allocator.dupe([]const u8, file_paths);
    defer allocator.free(sorted);
    std.mem.sort([]const u8, sorted, {}, pathLessThan);

    // ── 4. Read files in parallel ──────────────────────────────────────────
    // Pre-allocate one slot per file; workers write to independent slots →
    // no mutex required during reads.
    const results = try allocator.alloc(?FileResult, sorted.len);
    defer allocator.free(results);
    @memset(results, null);
    // Free page_allocator-owned content after writeOutput().
    defer for (results) |r| {
        if (r) |res| std.heap.page_allocator.free(res.content);
    };

    const cpu_count: u32 = @intCast(std.Thread.getCpuCount() catch 4);
    const n_jobs: u32 = args.jobs orelse cpu_count;

    var pool: std.Thread.Pool = undefined;
    try pool.init(.{ .allocator = allocator, .n_jobs = n_jobs });
    defer pool.deinit();

    var wg = std.Thread.WaitGroup{};
    for (sorted, 0..) |path, i| {
        pool.spawnWg(&wg, readFileWorker, .{ path, results, i });
    }
    pool.waitAndWork(&wg);

    // ── 5. Write Markdown output (sequential, ordered) ────────────────────
    try writeOutput(allocator, sorted, results, args.output_file);

    std.debug.print("wrote {d} file(s) → {s}\n", .{ sorted.len, args.output_file });
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "langTag extensions" {
    try std.testing.expectEqualStrings("zig", langTag("src/main.zig"));
    try std.testing.expectEqualStrings("python", langTag("script.py"));
    try std.testing.expectEqualStrings("rust", langTag("lib.rs"));
    try std.testing.expectEqualStrings("javascript", langTag("app.js"));
    try std.testing.expectEqualStrings("", langTag("no_extension"));
}

test "langTag special filenames" {
    try std.testing.expectEqualStrings("dockerfile", langTag("Dockerfile"));
    try std.testing.expectEqualStrings("makefile", langTag("Makefile"));
    try std.testing.expectEqualStrings("makefile", langTag("makefile"));
}

test "pathLessThan" {
    try std.testing.expect(pathLessThan({}, "a/b.zig", "a/c.zig"));
    try std.testing.expect(!pathLessThan({}, "z.zig", "a.zig"));
}

