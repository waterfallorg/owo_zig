//! gitignore.zig — parse `.gitignore` files and match paths against patterns.
//!
//! Supports:
//!   - Comments (`#`) and blank lines
//!   - Negation (`!`) lines (last matching rule wins, as per spec)
//!   - `*`  wildcard (matches within a path segment, not across `/`)
//!   - `**` wildcard (matches across path segments)
//!   - `?`  wildcard (single non-`/` character)
//!   - Leading `/`  (root-anchored pattern)
//!   - Trailing `/` (directory-only pattern)

const std = @import("std");

pub const Pattern = struct {
    /// The glob expression — owned, freed by Gitignore.deinit().
    segments: []const u8,
    anchored: bool,
    dir_only: bool,
    negated: bool,
};

pub const Gitignore = struct {
    patterns: []Pattern,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *Gitignore) void {
        for (self.patterns) |pat| self.allocator.free(pat.segments);
        self.allocator.free(self.patterns);
    }

    /// Returns true if `path` (relative to repo root, `/`-separated) should
    /// be ignored.  `is_dir` must be true when `path` refers to a directory.
    pub fn isIgnored(self: *const Gitignore, path: []const u8, is_dir: bool) bool {
        var ignored = false;
        for (self.patterns) |pat| {
            if (pat.dir_only and !is_dir) continue;
            if (matchPattern(pat, path)) {
                ignored = !pat.negated;
            }
        }
        return ignored;
    }
};

/// Parse a `.gitignore`-formatted string.
/// All pattern strings are duplicated into `allocator`-owned memory so the
/// caller can free `content` immediately after this call.
/// Call `.deinit()` on the returned value when done.
pub fn parse(allocator: std.mem.Allocator, content: []const u8) !Gitignore {
    var list = std.ArrayList(Pattern).empty;
    errdefer {
        for (list.items) |p| allocator.free(p.segments);
        list.deinit(allocator);
    }

    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimRight(u8, raw_line, "\r \t");
        if (line.len == 0 or line[0] == '#') continue;

        var rest: []const u8 = line;

        const negated = rest.len > 0 and rest[0] == '!';
        if (negated) rest = rest[1..];

        const anchored = rest.len > 0 and rest[0] == '/';
        if (anchored) rest = rest[1..];

        const dir_only = rest.len > 0 and rest[rest.len - 1] == '/';
        if (dir_only) rest = rest[0 .. rest.len - 1];

        if (rest.len == 0) continue;

        // Duplicate so patterns live independently of `content`.
        const owned = try allocator.dupe(u8, rest);
        try list.append(allocator, .{
            .segments = owned,
            .anchored = anchored,
            .dir_only = dir_only,
            .negated = negated,
        });
    }

    return Gitignore{
        .patterns = try list.toOwnedSlice(allocator),
        .allocator = allocator,
    };
}

/// Load and parse `.gitignore` from `dir`.
/// Returns an empty `Gitignore` when the file does not exist.
pub fn load(allocator: std.mem.Allocator, dir: std.fs.Dir) !Gitignore {
    const content = dir.readFileAlloc(allocator, ".gitignore", 1024 * 1024) catch |err| switch (err) {
        error.FileNotFound => return Gitignore{ .patterns = &.{}, .allocator = allocator },
        else => return err,
    };
    defer allocator.free(content); // safe: parse() dupes all strings
    return parse(allocator, content);
}

// ---------------------------------------------------------------------------
// Pattern matching
// ---------------------------------------------------------------------------

fn matchPattern(pat: Pattern, path: []const u8) bool {
    if (pat.anchored or std.mem.indexOfScalar(u8, pat.segments, '/') != null) {
        return globMatch(pat.segments, path);
    }
    // No slash in pattern → test against every individual path component.
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |comp| {
        if (globMatch(pat.segments, comp)) return true;
    }
    return false;
}

/// Glob matcher: `*` does not cross `/`; `**` does; `?` matches one non-`/` char.
pub fn globMatch(pattern: []const u8, text: []const u8) bool {
    return globMatchImpl(pattern, text);
}

fn globMatchImpl(pat: []const u8, txt: []const u8) bool {
    var pi: usize = 0;
    var ti: usize = 0;
    // Backtracking state for single `*`
    var star_pi: usize = std.math.maxInt(usize);
    var star_ti: usize = 0;

    while (ti < txt.len) {
        // Detect `**`
        if (pi + 1 < pat.len and pat[pi] == '*' and pat[pi + 1] == '*') {
            var after = pi + 2;
            if (after < pat.len and pat[after] == '/') after += 1;
            if (after >= pat.len) return true; // `**` at end matches everything
            // Try the rest of the pattern at every position in txt.
            var i: usize = ti;
            while (i <= txt.len) : (i += 1) {
                if (globMatchImpl(pat[after..], txt[i..])) return true;
            }
            return false;
        }

        if (pi < pat.len and pat[pi] == '*') {
            // Record backtrack point; advance pattern but not text.
            star_pi = pi;
            star_ti = ti;
            pi += 1;
        } else if (pi < pat.len and pat[pi] == '?' and txt[ti] != '/') {
            pi += 1;
            ti += 1;
        } else if (pi < pat.len and pat[pi] == txt[ti]) {
            pi += 1;
            ti += 1;
        } else if (star_pi != std.math.maxInt(usize) and txt[star_ti] != '/') {
            // Backtrack: let `*` consume one more non-`/` character.
            star_ti += 1;
            ti = star_ti;
            pi = star_pi + 1;
        } else {
            return false;
        }
    }

    // Consume any trailing `*` wildcards in the pattern.
    while (pi < pat.len and pat[pi] == '*') pi += 1;

    return pi >= pat.len;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "exact match" {
    try std.testing.expect(globMatch("foo", "foo"));
    try std.testing.expect(!globMatch("foo", "bar"));
    try std.testing.expect(!globMatch("foo", "foobar"));
}

test "single wildcard does not cross slash" {
    try std.testing.expect(globMatch("*.zig", "main.zig"));
    try std.testing.expect(globMatch("*.zig", ".zig"));
    try std.testing.expect(!globMatch("*.zig", "main.rs"));
    try std.testing.expect(!globMatch("*.zig", "src/main.zig"));
}

test "double star crosses slashes" {
    try std.testing.expect(globMatch("**/*.zig", "src/main.zig"));
    try std.testing.expect(globMatch("**/*.zig", "a/b/c/main.zig"));
    try std.testing.expect(!globMatch("**/*.zig", "main.rs"));
}

test "question mark" {
    try std.testing.expect(globMatch("fo?", "foo"));
    try std.testing.expect(!globMatch("fo?", "fo/o"));
}

test "parse dupes strings" {
    const content =
        \\# comment
        \\
        \\*.log
        \\!important.log
        \\/dist
        \\build/
    ;
    var g = try parse(std.testing.allocator, content);
    defer g.deinit();

    try std.testing.expectEqual(@as(usize, 4), g.patterns.len);
    try std.testing.expectEqualStrings("*.log", g.patterns[0].segments);
    try std.testing.expect(g.patterns[1].negated);
    try std.testing.expect(g.patterns[2].anchored);
    try std.testing.expect(g.patterns[3].dir_only);
}

test "isIgnored" {
    const content =
        \\node_modules
        \\*.log
        \\dist/
    ;
    var g = try parse(std.testing.allocator, content);
    defer g.deinit();

    try std.testing.expect(g.isIgnored("node_modules", true));
    try std.testing.expect(g.isIgnored("node_modules/index.js", false));
    try std.testing.expect(g.isIgnored("app.log", false));
    try std.testing.expect(g.isIgnored("dist", true));
    try std.testing.expect(!g.isIgnored("dist", false)); // dir_only, file → not ignored
    try std.testing.expect(!g.isIgnored("src/main.zig", false));
}
