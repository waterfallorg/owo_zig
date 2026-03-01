//! walker.zig — walk a directory tree and collect file paths that pass all filters.
//!
//! Filters applied in order:
//!   1. User-supplied ignore patterns  (-I flag, matched against each path component)
//!   2. Root `.gitignore`              (parsed on startup)
//!   3. Hidden-file filter             (path components starting with `.`)
//!
//! Returned paths are relative to the current working directory and are
//! safe to pass directly to `std.fs.cwd().openFile(...)`.

const std = @import("std");
const gitignore = @import("gitignore.zig");

pub const Options = struct {
    /// Patterns to ignore (already split by the caller, e.g. ["build", "*.log"]).
    ignore_patterns: []const []const u8,
    /// When false, path components starting with `.` are excluded.
    with_dotfiles: bool,
    /// Root directory to walk (relative to cwd or absolute).
    root: []const u8,
};

/// Collect every regular file under `opts.root` that passes all active filters.
///
/// Each returned string is allocated with `allocator` and is a path relative
/// to the cwd — suitable for both display and `openFile`.
/// The caller owns the returned slice and every string inside it.
pub fn collectFiles(allocator: std.mem.Allocator, opts: Options) ![]const []const u8 {
    var files = std.ArrayList([]const u8).empty;
    errdefer {
        for (files.items) |p| allocator.free(p);
        files.deinit(allocator);
    }

    var root_dir = try std.fs.cwd().openDir(opts.root, .{ .iterate = true });
    defer root_dir.close();

    // Load root .gitignore; returns empty Gitignore when file is absent.
    var gi = try gitignore.load(allocator, root_dir);
    defer gi.deinit();

    // Normalise root for path joining (strip trailing slashes, strip leading `./`).
    const root_clean = normaliseRoot(opts.root);

    var walker = try root_dir.walk(allocator);
    defer walker.deinit();

    while (try walker.next()) |entry| {
        // entry.path uses the platform separator; normalise to `/`.
        const rel_path = try normaliseSep(allocator, entry.path);
        defer allocator.free(rel_path);

        const is_dir = entry.kind == .directory;

        // ── Filter 1: user ignore patterns ─────────────────────────────────
        if (matchesAnyPattern(opts.ignore_patterns, rel_path)) continue;

        // ── Filter 2: .gitignore ────────────────────────────────────────────
        if (gi.isIgnored(rel_path, is_dir)) continue;

        // ── Filter 3: hidden files ──────────────────────────────────────────
        if (!opts.with_dotfiles and hasDotComponent(rel_path)) continue;

        if (is_dir) continue; // only interested in files

        // Build the cwd-relative path used for both opening and display.
        const full_path = if (root_clean.len == 0)
            try allocator.dupe(u8, rel_path)
        else
            try std.mem.join(allocator, "/", &.{ root_clean, rel_path });

        try files.append(allocator, full_path);
    }

    return files.toOwnedSlice(allocator);
}

// ---------------------------------------------------------------------------
// Internal helpers
// ---------------------------------------------------------------------------

/// Returns true if any component of `path` matches at least one pattern.
fn matchesAnyPattern(patterns: []const []const u8, path: []const u8) bool {
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |component| {
        for (patterns) |pat| {
            if (gitignore.globMatch(pat, component)) return true;
        }
    }
    return false;
}

/// Returns true if any component of `path` starts with `.`
/// (ignoring the special tokens `.` and `..`).
fn hasDotComponent(path: []const u8) bool {
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |comp| {
        if (comp.len > 0 and comp[0] == '.' and
            !std.mem.eql(u8, comp, ".") and
            !std.mem.eql(u8, comp, ".."))
        {
            return true;
        }
    }
    return false;
}

/// Return a copy of `path` with every platform separator replaced by `/`.
/// The caller owns the returned slice.
fn normaliseSep(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const buf = try allocator.dupe(u8, path);
    if (std.fs.path.sep != '/') {
        for (buf) |*c| if (c.* == std.fs.path.sep) {
            c.* = '/';
        };
    }
    return buf;
}

/// Strip a leading `./` and any trailing slashes / backslashes from `root`.
/// Returns a slice into the original string (no allocation).
fn normaliseRoot(root: []const u8) []const u8 {
    var r = root;
    if (std.mem.startsWith(u8, r, "./")) r = r[2..];
    if (std.mem.startsWith(u8, r, ".\\")) r = r[2..];
    r = std.mem.trimRight(u8, r, "/\\");
    // "." means current directory — treat as empty prefix
    if (std.mem.eql(u8, r, ".")) return "";
    return r;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "hasDotComponent" {
    try std.testing.expect(hasDotComponent(".git/config"));
    try std.testing.expect(hasDotComponent("src/.hidden"));
    try std.testing.expect(!hasDotComponent("src/main.zig"));
    try std.testing.expect(!hasDotComponent("readme.md"));
}

test "matchesAnyPattern" {
    const pats = &[_][]const u8{ "node_modules", "*.log", "build" };
    try std.testing.expect(matchesAnyPattern(pats, "node_modules/index.js"));
    try std.testing.expect(matchesAnyPattern(pats, "logs/app.log"));
    try std.testing.expect(matchesAnyPattern(pats, "build/out.o"));
    try std.testing.expect(!matchesAnyPattern(pats, "src/main.zig"));
}

test "normaliseRoot" {
    try std.testing.expectEqualStrings("", normaliseRoot("."));
    try std.testing.expectEqualStrings("", normaliseRoot("./"));
    try std.testing.expectEqualStrings("src", normaliseRoot("./src/"));
    try std.testing.expectEqualStrings("myproject", normaliseRoot("myproject"));
}
