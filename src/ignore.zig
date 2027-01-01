// SPDX-License-Identifier: GPL-3.0-only
//! Bounded wildcard matching and cached rule evaluation for repository ignore rules.
const std = @import("std");
const Repo = @import("Repo.zig");
const worktree = @import("worktree.zig");

const max_match_steps: usize = 1000000;
const max_match_states: usize = 256;
const max_cached_dirs: usize = 100000;
const max_cached_missing_dirs: usize = 8192;
const max_cached_rules: usize = 100000;
const max_ignore_file_bytes: usize = 1024 * 1024;
const max_dir_depth: usize = 256;

const PatternClass = enum {
    literal,
    suffix_ext,
    simple_glob,
    complex_glob,
};

fn classifyPattern(pattern: []const u8) PatternClass {
    var has_star = false;
    var has_question = false;
    var has_slash = false;
    var star_count: usize = 0;
    for (pattern, 0..) |c, i| {
        if (c == '\\' or c == '[') {
            return .complex_glob;
        } else if (c == '*') {
            if (i + 1 < pattern.len and pattern[i + 1] == '*') return .complex_glob;
            has_star = true;
            star_count += 1;
        } else if (c == '?') {
            has_question = true;
        } else if (c == '/') {
            has_slash = true;
        }
    }
    if (!has_star and !has_question) return .literal;
    if (star_count == 1 and !has_question and !has_slash and pattern.len >= 2 and pattern[0] == '*') {
        return .suffix_ext;
    }
    return .simple_glob;
}

fn matchSimpleGlob(pattern: []const u8, path: []const u8) bool {
    var p: usize = 0;
    var s: usize = 0;
    var star_p: ?usize = null;
    var star_s: usize = 0;
    while (s < path.len) {
        if (p < pattern.len and pattern[p] == '*') {
            star_p = p;
            star_s = s;
            p += 1;
        } else if (p < pattern.len and ((pattern[p] == '?' and path[s] != '/') or pattern[p] == path[s])) {
            p += 1;
            s += 1;
        } else if (star_p) |sp| {
            if (path[star_s] == '/') return false;
            star_s += 1;
            s = star_s;
            p = sp + 1;
        } else {
            return false;
        }
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

pub fn matches(pattern: []const u8, path: []const u8) !bool {
    if (pattern.len > 4096 or path.len > 4096) return error.IgnorePatternTooLong;
    switch (classifyPattern(pattern)) {
        .literal => return std.mem.eql(u8, pattern, path),
        .suffix_ext => {
            const ext = pattern[1..];
            if (path.len < ext.len or !std.mem.endsWith(u8, path, ext)) return false;
            return std.mem.findScalar(u8, path[0 .. path.len - ext.len], '/') == null;
        },
        .simple_glob => return matchSimpleGlob(pattern, path),
        .complex_glob => {},
    }

    const State = struct { pattern: usize, path: usize };
    var states: [max_match_states]State = undefined;
    var count: usize = 1;
    states[0] = .{ .pattern = 0, .path = 0 };
    for (0..max_match_steps) |_| {
        if (count == 0) return false;
        count -= 1;
        var p = states[count].pattern;
        var s = states[count].path;
        while (p < pattern.len) {
            const c = pattern[p];
            if (c == '*') {
                const start = p;
                while (p < pattern.len and pattern[p] == '*') p += 1;
                const cross_slash = p - start >= 2;
                if (count >= states.len) return error.IgnorePatternTooComplex;
                if (s < path.len and (cross_slash or path[s] != '/')) {
                    states[count] = .{ .pattern = start, .path = s + 1 };
                    count += 1;
                }
                if (cross_slash and p < pattern.len and pattern[p] == '/') {
                    if (count >= states.len) return error.IgnorePatternTooComplex;
                    states[count] = .{ .pattern = p + 1, .path = s };
                    count += 1;
                }
                continue;
            }
            if (s >= path.len) break;
            if (c == '?') {
                if (path[s] == '/') break;
                p += 1;
                s += 1;
            } else if (c == '\\') {
                p += 1;
                if (p >= pattern.len or pattern[p] != path[s]) break;
                p += 1;
                s += 1;
            } else if (c == '[') {
                const end = std.mem.findScalarPos(u8, pattern, p + 1, ']') orelse return error.InvalidIgnorePattern;
                var i = p + 1;
                var negate = false;
                if (i < end and (pattern[i] == '!' or pattern[i] == '^')) {
                    negate = true;
                    i += 1;
                }
                var found = false;
                while (i < end) : (i += 1) {
                    if (i + 2 < end and pattern[i + 1] == '-') {
                        if (path[s] >= pattern[i] and path[s] <= pattern[i + 2]) found = true;
                        i += 2;
                    } else if (path[s] == pattern[i]) found = true;
                }
                if (path[s] == '/' or found == negate) break;
                p = end + 1;
                s += 1;
            } else {
                if (c != path[s]) break;
                p += 1;
                s += 1;
            }
        }
        if (p == pattern.len and s == path.len) return true;
    }
    return error.IgnorePatternTooComplex;
}

const RuleKind = enum {
    literal,
    suffix_ext,
    glob,
};

const Rule = struct {
    pattern: []const u8,
    negate: bool,
    dir_only: bool,
    anchored: bool,
    has_slash: bool,
    kind: RuleKind,
};

const RuleSet = struct {
    data: []u8,
    rules: []Rule,

    fn deinit(self: *RuleSet, allocator: std.mem.Allocator) void {
        allocator.free(self.rules);
        allocator.free(self.data);
    }
};

fn basenameOf(path: []const u8) []const u8 {
    const slash = std.mem.findScalarLast(u8, path, '/') orelse return path;
    return path[slash + 1 ..];
}

/// Parses raw ignore-file bytes into a `RuleSet`, taking ownership of `data` on success.
/// On error, caller still owns `data`.
fn parseRuleSet(allocator: std.mem.Allocator, data: []u8, remaining_budget: usize) !RuleSet {
    var list: std.ArrayList(Rule) = .empty;
    errdefer list.deinit(allocator);

    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw| {
        var pattern = std.mem.trimEnd(u8, raw, "\r ");
        if (pattern.len == 0 or pattern[0] == '#') continue;
        const negate = pattern[0] == '!';
        if (negate) pattern = pattern[1..];
        if (pattern.len == 0) continue;
        const dir_only = pattern[pattern.len - 1] == '/';
        if (dir_only) pattern = pattern[0 .. pattern.len - 1];
        const anchored = pattern.len > 0 and pattern[0] == '/';
        if (anchored) pattern = pattern[1..];
        const has_slash = std.mem.findScalar(u8, pattern, '/') != null;
        const kind: RuleKind = switch (classifyPattern(pattern)) {
            .literal => .literal,
            .suffix_ext => .suffix_ext,
            .simple_glob, .complex_glob => .glob,
        };
        if (list.items.len >= remaining_budget) return error.TooManyIgnoreRules;
        try list.append(allocator, .{
            .pattern = pattern,
            .negate = negate,
            .dir_only = dir_only,
            .anchored = anchored,
            .has_slash = has_slash,
            .kind = kind,
        });
    }
    return .{
        .data = data,
        .rules = try list.toOwnedSlice(allocator),
    };
}

fn evaluateRuleSet(set: *const RuleSet, path: []const u8, directory: bool, previous: bool) !bool {
    var result = previous;
    for (set.rules) |rule| {
        if ((!rule.negate) == result) continue;
        if (rule.dir_only and !directory) continue;
        const candidate = if (!rule.anchored and !rule.has_slash) basenameOf(path) else path;
        const matched = switch (rule.kind) {
            .literal => std.mem.eql(u8, rule.pattern, candidate),
            .suffix_ext => blk: {
                const ext = rule.pattern[1..];
                if (candidate.len < ext.len or !std.mem.endsWith(u8, candidate, ext)) break :blk false;
                if (!rule.anchored and !rule.has_slash) break :blk true;
                break :blk std.mem.findScalar(u8, candidate[0 .. candidate.len - ext.len], '/') == null;
            },
            .glob => try matches(rule.pattern, candidate),
        };
        if (matched) result = !rule.negate;
    }
    return result;
}

/// Cached ignore-rule evaluator. Loads `.git/info/exclude` once on `init` and caches
/// each directory's `.gitignore` rules on first lookup.
pub const Matcher = struct {
    repo: Repo,
    extra_exclude: ?RuleSet,
    exclude: ?RuleSet,
    dir_rules: std.StringHashMapUnmanaged(?RuleSet),
    total_rules: usize,
    cached_missing_dirs: usize = 0,
    ignore_case: bool = false,

    pub fn init(repo: Repo) !Matcher {
        return initWithExcludes(repo, null);
    }

    pub fn initWithExcludes(repo: Repo, extra_excludes_path: ?[]const u8) !Matcher {
        var total_rules: usize = 0;
        var extra_exclude: ?RuleSet = null;
        errdefer if (extra_exclude) |*set| set.deinit(repo.allocator);
        if (extra_excludes_path) |ep| {
            if (ep.len > 0) {
                // misra-lint: allow deprecated_api std.fs.path.isAbsolute is current; this is not deprecated std.Io.Dir.path.
                const base_dir = if (std.fs.path.isAbsolute(ep)) std.Io.Dir.cwd() else repo.dir;
                const extra_bytes = base_dir.readFileAlloc(repo.io, ep, repo.allocator, .limited(max_ignore_file_bytes)) catch |err| switch (err) {
                    error.FileNotFound, error.NotDir, error.AccessDenied => null,
                    else => return err,
                };
                if (extra_bytes) |bytes| {
                    errdefer repo.allocator.free(bytes);
                    const parsed = try parseRuleSet(repo.allocator, bytes, max_cached_rules);
                    total_rules += parsed.rules.len;
                    extra_exclude = parsed;
                }
            }
        }
        var exclude: ?RuleSet = null;
        const exclude_bytes = repo.read("info/exclude") catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (exclude_bytes) |bytes| {
            errdefer repo.allocator.free(bytes);
            const remaining = max_cached_rules - total_rules;
            const parsed = try parseRuleSet(repo.allocator, bytes, remaining);
            total_rules += parsed.rules.len;
            exclude = parsed;
        }
        return .{
            .repo = repo,
            .extra_exclude = extra_exclude,
            .exclude = exclude,
            .dir_rules = .empty,
            .total_rules = total_rules,
            .ignore_case = false,
        };
    }

    pub fn deinit(self: *Matcher) void {
        if (self.extra_exclude) |*set| set.deinit(self.repo.allocator);
        if (self.exclude) |*set| set.deinit(self.repo.allocator);
        var it = self.dir_rules.iterator();
        while (it.next()) |entry| {
            self.repo.allocator.free(entry.key_ptr.*);
            if (entry.value_ptr.*) |*set| set.deinit(self.repo.allocator);
        }
        self.dir_rules.deinit(self.repo.allocator);
    }

    fn loadDirRules(self: *Matcher, prefix: []const u8) !?*const RuleSet {
        if (self.dir_rules.getPtr(prefix)) |cached| {
            return if (cached.*) |*set| set else null;
        }

        var path_buf: [4096]u8 = undefined;
        const ignore_path = std.mem.print(&path_buf, "{s}.gitignore", .{prefix}) catch return error.UnsafeTreePath;
        const loaded_bytes: ?[]u8 = blk: {
            const p = worktree.parent(self.repo, ignore_path, false) catch |err| switch (err) {
                error.FileNotFound, error.NotDir, error.SymLinkLoop => break :blk null,
                else => return err,
            };
            defer p.dir.close(self.repo.io);
            break :blk p.dir.readFileAlloc(self.repo.io, p.name, self.repo.allocator, .limited(max_ignore_file_bytes)) catch |err| switch (err) {
                error.FileNotFound => null,
                else => return err,
            };
        };

        var rule_set: ?RuleSet = null;
        if (loaded_bytes) |bytes| {
            errdefer self.repo.allocator.free(bytes);
            if (self.dir_rules.count() - self.cached_missing_dirs >= max_cached_dirs) return error.TooManyIgnoreRules;
            const remaining = max_cached_rules - self.total_rules;
            rule_set = try parseRuleSet(self.repo.allocator, bytes, remaining);
        } else if (self.cached_missing_dirs >= max_cached_missing_dirs) {
            return null;
        }
        errdefer if (rule_set) |*set| set.deinit(self.repo.allocator);

        const key = try self.repo.allocator.dupe(u8, prefix);
        errdefer self.repo.allocator.free(key);
        try self.dir_rules.put(self.repo.allocator, key, rule_set);
        if (rule_set) |set| {
            self.total_rules += set.rules.len;
        } else {
            self.cached_missing_dirs += 1;
        }

        const stored = self.dir_rules.getPtr(key) orelse return null;
        return if (stored.*) |*set| set else null;
    }

    fn evaluateSet(self: *const Matcher, set: *const RuleSet, rel: []const u8, directory: bool, initial: bool) !bool {
        if (!self.ignore_case) return evaluateRuleSet(set, rel, directory, initial);
        if (rel.len > 4096) return error.IgnorePatternTooLong;
        var rel_lower_buf: [4096]u8 = @splat(0);
        for (rel, 0..) |c, i| rel_lower_buf[i] = std.ascii.toLower(c);
        const rel_lower = rel_lower_buf[0..rel.len];
        const base = if (std.mem.findScalarLast(u8, rel_lower, '/')) |slash| rel_lower[slash + 1 ..] else rel_lower;
        var pat_lower_buf: [4096]u8 = @splat(0);
        var result = initial;
        for (set.rules) |rule| {
            if (rule.dir_only and !directory) continue;
            if ((!rule.negate) == result) continue;
            if (rule.pattern.len > 4096) return error.IgnorePatternTooLong;
            for (rule.pattern, 0..) |c, i| pat_lower_buf[i] = std.ascii.toLower(c);
            const pat_lower = pat_lower_buf[0..rule.pattern.len];
            const target = if (rule.anchored or rule.has_slash) rel_lower else base;
            if (try matches(pat_lower, target)) {
                result = !rule.negate;
            }
        }
        return result;
    }

    pub fn isIgnored(self: *Matcher, path: []const u8, directory: bool) !bool {
        var result = false;
        if (self.extra_exclude) |*set| {
            result = try self.evaluateSet(set, path, directory, result);
        }
        if (self.exclude) |*set| {
            result = try self.evaluateSet(set, path, directory, result);
        }
        var base: usize = 0;
        for (0..max_dir_depth) |_| {
            if (try self.loadDirRules(path[0..base])) |set| {
                result = try self.evaluateSet(set, path[base..], directory, result);
            }
            const slash = std.mem.findScalarPos(u8, path, base, '/') orelse return result;
            base = slash + 1;
        }
        return error.PathTooDeep;
    }
};

/// Patterns of `info/sparse-checkout`.
pub const SparsePatterns = struct {
    set: RuleSet,

    /// Takes ownership of `data` on success. On error, caller still owns `data`.
    pub fn init(allocator: std.mem.Allocator, data: []u8) !SparsePatterns {
        return .{ .set = try parseRuleSet(allocator, data, max_cached_rules) };
    }

    pub fn deinit(self: *SparsePatterns, allocator: std.mem.Allocator) void {
        self.set.deinit(allocator);
    }

    /// The last rule that matches the path decides; without one, the nearest parent directory with a
    /// matching rule does. A path that no rule matches is excluded.
    pub fn includes(self: *const SparsePatterns, path: []const u8) !bool {
        if (!worktree.validPath(path)) return error.UnsafeTreePath;
        var current = path;
        for (0..max_dir_depth) |depth| {
            const included = try evaluateRuleSet(&self.set, current, depth > 0, false);
            // Only a matching rule gives the same result for both starting values.
            if (included == try evaluateRuleSet(&self.set, current, depth > 0, true)) return included;
            const slash = std.mem.findScalarLast(u8, current, '/') orelse return false;
            current = current[0..slash];
        }
        return error.UnsafeTreePath;
    }
};

fn rules(bytes: []const u8, path: []const u8, directory: bool, previous: bool) !bool {
    var result = previous;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw| {
        var pattern = std.mem.trimEnd(u8, raw, "\r ");
        if (pattern.len == 0 or pattern[0] == '#') continue;
        const negate = pattern[0] == '!';
        if (negate) pattern = pattern[1..];
        if (pattern.len == 0) continue;
        const dir_only = pattern[pattern.len - 1] == '/';
        if (dir_only) pattern = pattern[0 .. pattern.len - 1];
        if (dir_only and !directory) continue;
        const anchored = pattern.len > 0 and pattern[0] == '/';
        if (anchored) pattern = pattern[1..];
        if ((!negate) == result) continue;
        const candidate = if (!anchored and std.mem.findScalar(u8, pattern, '/') == null) basenameOf(path) else path;
        if (try matches(pattern, candidate)) result = !negate;
    }
    return result;
}

pub fn ignored(repo: Repo, path: []const u8, directory: bool) !bool {
    var matcher = try Matcher.init(repo);
    defer matcher.deinit();
    return matcher.isIgnored(path, directory);
}

fn testSparse(patterns: []const u8, path: []const u8) !bool {
    const allocator = std.testing.allocator;
    const bytes = try allocator.dupe(u8, patterns);
    var set = SparsePatterns.init(allocator, bytes) catch |err| {
        allocator.free(bytes);
        return err;
    };
    defer set.deinit(allocator);
    return set.includes(path);
}

test "sparse patterns decide by the nearest matching path component" {
    const excluded = "/*\n!/docs/\n!/tests/\n";
    try std.testing.expect(try testSparse(excluded, "README.md"));
    try std.testing.expect(try testSparse(excluded, "src/main.zig"));
    try std.testing.expect(!try testSparse(excluded, "docs/new.md"));
    try std.testing.expect(!try testSparse(excluded, "tests/nested/new.py"));

    const cone = "/*\n!/*/\n/a/\n!/a/*/\n/a/b/\n";
    try std.testing.expect(try testSparse(cone, "top.txt"));
    try std.testing.expect(try testSparse(cone, "a/file"));
    try std.testing.expect(try testSparse(cone, "a/b/deep/file"));
    try std.testing.expect(!try testSparse(cone, "a/c/file"));
    try std.testing.expect(!try testSparse(cone, "other/file"));

    // A rule for the file wins over a later rule for its directory.
    const file_first = "/docs/keep.md\n!/docs/\n";
    try std.testing.expect(try testSparse(file_first, "docs/keep.md"));
    try std.testing.expect(!try testSparse(file_first, "docs/other.md"));
    try std.testing.expect(!try testSparse("", "docs/other.md"));
    try std.testing.expectError(error.UnsafeTreePath, testSparse("/*\n", "../x"));
}

test "wildcards distinguish path separators and recursive patterns" {
    try std.testing.expect(try matches("*.zig", "main.zig"));
    try std.testing.expect(!try matches("*.zig", "src/main.zig"));
    try std.testing.expect(try matches("**/*.zig", "main.zig"));
    try std.testing.expect(try matches("**/*.zig", "src/a/main.zig"));
    try std.testing.expect(try matches("[a-c]?.zig", "ab.zig"));
    try std.testing.expect(!try matches("[!a-c]*", "abc"));
    try std.testing.expect(try matches("\\#file", "#file"));
    try std.testing.expect(try matches("a*b/c*d", "axb/cyd"));
    try std.testing.expect(!try matches("a*b/c*d", "axb/cyb/cyd"));
    try std.testing.expect(try matches("exact.txt", "exact.txt"));
    try std.testing.expect(!try matches("exact.txt", "other.txt"));
}

test "ignore rules respect negation anchors and directories" {
    try std.testing.expect(try rules("*.zig\n!keep.zig\n", "foo.zig", false, false));
    try std.testing.expect(!try rules("*.zig\n!keep.zig\n", "keep.zig", false, false));
    try std.testing.expect(!try rules("/build/\n", "src/build", true, false));
    try std.testing.expect(try rules("build/\n", "src/build", true, false));
}

test "pre-parsed RuleSet matches negation, suffix_ext, literal, and glob rules" {
    const allocator = std.testing.allocator;
    const raw = try allocator.dupe(u8, "*.zig\n!keep.zig\n/build/\nfoo/bar.txt\n");
    var set = parseRuleSet(allocator, raw, max_cached_rules) catch |err| {
        allocator.free(raw);
        return err;
    };
    defer set.deinit(allocator);
    try std.testing.expect(try evaluateRuleSet(&set, "src/main.zig", false, false));
    try std.testing.expect(!try evaluateRuleSet(&set, "src/keep.zig", false, false));
    try std.testing.expect(try evaluateRuleSet(&set, "build", true, false));
    try std.testing.expect(!try evaluateRuleSet(&set, "src/build", true, false));
    try std.testing.expect(try evaluateRuleSet(&set, "foo/bar.txt", false, false));
}

test "missing ignore files cannot exhaust the rule cache" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, ".git", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/HEAD", .data = "ref: refs/heads/main\n" });
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &path);
    const repo = try Repo.open(std.testing.allocator, io, path[0..len]);
    defer repo.close();
    var matcher = try Matcher.init(repo);
    defer matcher.deinit();
    for (0..max_cached_missing_dirs + 1) |i| {
        var buf: [32]u8 = undefined;
        const prefix = try std.mem.print(&buf, "dir{d}/", .{i});
        try std.testing.expect(try matcher.loadDirRules(prefix) == null);
    }
    try std.testing.expectEqual(max_cached_missing_dirs, matcher.dir_rules.count());
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "*.tmp\n" });
    try std.testing.expect(try matcher.loadDirRules("") != null);
    try std.testing.expectEqual(1, matcher.total_rules);
}
