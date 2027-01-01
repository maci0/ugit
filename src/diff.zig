// SPDX-License-Identifier: GPL-3.0-only
//! Pathspec filtering, iterative Myers line diff, commit show, and line blame.
const std = @import("std");
const Repo = @import("Repo.zig");
const graph = @import("graph.zig");
const objects = @import("objects.zig");
const worktree = @import("worktree.zig");
const pack = @import("pack.zig");

pub const max_pathspecs: usize = 1024;
pub const max_diff_lines: usize = 2_000_000;
pub const max_edit_distance: usize = 1024;
const max_match_steps: usize = 1_000_000;
const max_match_states: usize = 256;
const max_path_len: usize = 4096;
const max_stat_graph_width: usize = 50;
const zero_oid: objects.Oid = @splat(0);

pub const Pathspec = struct {
    pattern: []const u8,
    exclude: bool,
    icase: bool,
    has_glob: bool,
};

pub const Pathspecs = struct {
    items: [max_pathspecs]Pathspec = undefined,
    len: usize = 0,
    has_positive: bool = false,
    has_exclude: bool = false,

    /// Parses Git pathspec arguments without heap allocation; returned slices borrow `args`.
    pub fn parse(args: []const []const u8) !Pathspecs {
        return parseWithLiteral(args, false);
    }

    pub fn parseWithLiteral(raw_args: []const []const u8, force_literal: bool) !Pathspecs {
        if (raw_args.len > max_pathspecs) return error.TooManyPathspecs;
        var result: Pathspecs = .{};
        for (raw_args) |raw| {
            const spec = try parseOnePathspec(raw, force_literal);
            result.items[result.len] = spec;
            result.len += 1;
            if (spec.exclude) {
                result.has_exclude = true;
            } else {
                result.has_positive = true;
            }
        }
        return result;
    }

    pub inline fn matches(self: *const Pathspecs, path: []const u8) !bool {
        if (path.len > max_path_len) return error.PathTooLong;
        if (self.has_exclude) {
            for (self.items[0..self.len]) |spec| {
                if (!spec.exclude) continue;
                if (try matchPathspec(spec, path)) return false;
            }
        }
        if (!self.has_positive) return true;
        for (self.items[0..self.len]) |spec| {
            if (spec.exclude) continue;
            if (try matchPathspec(spec, path)) return true;
        }
        return false;
    }

    /// Returns false only when no file under directory `prefix` can possibly match.
    pub fn mayMatchPrefix(self: *const Pathspecs, prefix: []const u8) bool {
        if (prefix.len == 0) return true;
        for (self.items[0..self.len]) |spec| {
            if (!spec.exclude or spec.has_glob) continue;
            if (spec.pattern.len == 0) return false;
            if (prefix.len >= spec.pattern.len and
                sliceEqual(prefix[0..spec.pattern.len], spec.pattern, spec.icase) and
                (prefix.len == spec.pattern.len or prefix[spec.pattern.len] == '/'))
            {
                return false;
            }
        }
        if (!self.has_positive) return true;
        for (self.items[0..self.len]) |spec| {
            if (spec.exclude) continue;
            if (spec.has_glob or spec.pattern.len == 0) return true;
            if (prefix.len >= spec.pattern.len) {
                if (sliceEqual(prefix[0..spec.pattern.len], spec.pattern, spec.icase) and
                    (prefix.len == spec.pattern.len or prefix[spec.pattern.len] == '/'))
                {
                    return true;
                }
            } else {
                if (sliceEqual(spec.pattern[0..prefix.len], prefix, spec.icase) and
                    spec.pattern[prefix.len] == '/')
                {
                    return true;
                }
            }
        }
        return false;
    }
};

fn parseOnePathspec(raw: []const u8, force_literal: bool) !Pathspec {
    if (raw.len > max_path_len) return error.PathTooLong;
    var exclude = false;
    var icase = false;
    var literal = force_literal;
    var rest = raw;

    if (!force_literal and std.mem.startsWith(u8, rest, ":(")) {
        const close = std.mem.findScalarPos(u8, rest, 2, ')') orelse return error.InvalidPathspec;
        const magic_list = rest[2..close];
        if (magic_list.len > 0) {
            var parts = std.mem.splitScalar(u8, magic_list, ',');
            while (parts.next()) |kw| {
                if (std.mem.eql(u8, kw, "exclude")) {
                    exclude = true;
                } else if (std.mem.eql(u8, kw, "icase")) {
                    icase = true;
                } else if (std.mem.eql(u8, kw, "literal")) {
                    literal = true;
                } else if (std.mem.eql(u8, kw, "top")) {
                    // Already evaluated relative to repository root.
                } else {
                    return error.InvalidPathspec;
                }
            }
        }
        rest = rest[close + 1 ..];
    } else if (!force_literal and (std.mem.startsWith(u8, rest, ":!") or std.mem.startsWith(u8, rest, ":^"))) {
        exclude = true;
        rest = rest[2..];
    }

    // Normalize leading "./" and trailing "/".
    var strip_steps: usize = 0;
    while (std.mem.startsWith(u8, rest, "./")) : (strip_steps += 1) {
        if (strip_steps >= max_path_len) return error.InvalidPathspec;
        rest = rest[2..];
    }
    while (rest.len > 0 and rest[rest.len - 1] == '/') {
        rest = rest[0 .. rest.len - 1];
    }
    if (std.mem.eql(u8, rest, ".")) {
        rest = "";
    }

    var has_glob = false;
    if (!literal) {
        for (rest) |c| {
            if (c == '*' or c == '?' or c == '[') {
                has_glob = true;
                break;
            }
        }
    }

    return .{
        .pattern = rest,
        .exclude = exclude,
        .icase = icase,
        .has_glob = has_glob,
    };
}

fn charEqual(a: u8, b: u8, icase: bool) bool {
    if (icase) return std.ascii.toLower(a) == std.ascii.toLower(b);
    return a == b;
}

fn sliceEqual(a: []const u8, b: []const u8, icase: bool) bool {
    if (a.len != b.len) return false;
    if (!icase) return std.mem.eql(u8, a, b);
    for (a, b) |ca, cb| {
        if (std.ascii.toLower(ca) != std.ascii.toLower(cb)) return false;
    }
    return true;
}

inline fn matchPathspec(spec: Pathspec, path: []const u8) !bool {
    const pattern = spec.pattern;
    if (pattern.len == 0) return true;
    if (!spec.has_glob) {
        if (path.len < pattern.len) return false;
        if (!spec.icase and path[0] != pattern[0]) return false;
        if (!sliceEqual(path[0..pattern.len], pattern, spec.icase)) return false;
        return path.len == pattern.len or path[pattern.len] == '/';
    }
    return matchGlob(pattern, path, spec.icase);
}

fn matchCharClass(pattern: []const u8, start: usize, ch: u8, icase: bool) ?struct { matched: bool, next_p: usize } {
    var p = start + 1;
    if (p >= pattern.len) return null;
    var negated = false;
    if (pattern[p] == '!' or pattern[p] == '^') {
        negated = true;
        p += 1;
    }
    var matched = false;
    const first = p;
    while (p < pattern.len) {
        if (pattern[p] == ']' and p > first) {
            return .{ .matched = if (negated) !matched else matched, .next_p = p + 1 };
        }
        const lo = pattern[p];
        if (p + 2 < pattern.len and pattern[p + 1] == '-' and pattern[p + 2] != ']') {
            const hi = pattern[p + 2];
            const c_cmp = if (icase) std.ascii.toLower(ch) else ch;
            const lo_cmp = if (icase) std.ascii.toLower(lo) else lo;
            const hi_cmp = if (icase) std.ascii.toLower(hi) else hi;
            if (c_cmp >= lo_cmp and c_cmp <= hi_cmp) matched = true;
            p += 3;
        } else {
            if (charEqual(lo, ch, icase)) matched = true;
            p += 1;
        }
    }
    return null;
}

/// Iterative bounded Git-pathspec glob matcher (`*` crosses `/`, `**/` matches 0+ dirs,
/// and a matched directory prefix matches descendants).
fn matchGlob(pattern: []const u8, path: []const u8, icase: bool) !bool {
    const State = struct { p: usize, s: usize };
    var states: [max_match_states]State = undefined;
    var count: usize = 1;
    states[0] = .{ .p = 0, .s = 0 };

    for (0..max_match_steps) |_| {
        if (count == 0) return false;
        count -= 1;
        var p = states[count].p;
        var s = states[count].s;

        while (p < pattern.len) {
            const c = pattern[p];
            if (c == '*') {
                const star_start = p;
                while (p < pattern.len and pattern[p] == '*') p += 1;
                const is_double = (p - star_start) >= 2;
                // Consume one more char from `path` on backtrack.
                if (s < path.len) {
                    if (count >= states.len) return error.PathspecTooComplex;
                    states[count] = .{ .p = star_start, .s = s + 1 };
                    count += 1;
                }
                // `**/` can match zero leading directories.
                if (is_double and p < pattern.len and pattern[p] == '/') {
                    if (count >= states.len) return error.PathspecTooComplex;
                    states[count] = .{ .p = p + 1, .s = s };
                    count += 1;
                }
                continue;
            }
            if (s >= path.len) break;
            if (c == '?') {
                p += 1;
                s += 1;
            } else if (c == '[') {
                const cls = matchCharClass(pattern, p, path[s], icase) orelse {
                    if (!charEqual(c, path[s], icase)) break;
                    p += 1;
                    s += 1;
                    continue;
                };
                if (!cls.matched) break;
                p = cls.next_p;
                s += 1;
            } else {
                if (!charEqual(c, path[s], icase)) break;
                p += 1;
                s += 1;
            }
        }
        if (p == pattern.len and (s == path.len or (s < path.len and path[s] == '/'))) {
            return true;
        }
    }
    return error.PathspecTooComplex;
}

fn needsQuoting(path: []const u8) bool {
    for (path) |byte| {
        if (byte < 0x20 or byte >= 0x7f or byte == '\\' or byte == '"') return true;
    }
    return false;
}

fn writeQuotedBytes(writer: *std.Io.Writer, path: []const u8) !void {
    for (path) |byte| {
        switch (byte) {
            '\\' => try writer.writeAll("\\\\"),
            '"' => try writer.writeAll("\\\""),
            0x07 => try writer.writeAll("\\a"),
            0x08 => try writer.writeAll("\\b"),
            0x09 => try writer.writeAll("\\t"),
            0x0a => try writer.writeAll("\\n"),
            0x0b => try writer.writeAll("\\v"),
            0x0c => try writer.writeAll("\\f"),
            0x0d => try writer.writeAll("\\r"),
            else => {
                if (byte < 0x20 or byte >= 0x7f) {
                    try writer.print("\\{o:0>3}", .{byte});
                } else {
                    try writer.writeByte(byte);
                }
            },
        }
    }
}

fn writePrefixedPath(writer: *std.Io.Writer, prefix: []const u8, path: []const u8, quote_path: bool) !void {
    if (!quote_path or !needsQuoting(path)) {
        try writer.writeAll(prefix);
        try writer.writeAll(path);
        return;
    }
    try writer.writeByte('"');
    try writer.writeAll(prefix);
    try writeQuotedBytes(writer, path);
    try writer.writeByte('"');
}

pub fn writePath(writer: *std.Io.Writer, path: []const u8, quote_path: bool) !void {
    if (!quote_path or !needsQuoting(path)) {
        try writer.writeAll(path);
        return;
    }
    try writer.writeByte('"');
    try writeQuotedBytes(writer, path);
    try writer.writeByte('"');
}

pub fn isBinary(data: []const u8) bool {
    const check_len = @min(data.len, 8000);
    return std.mem.findScalar(u8, data[0..check_len], 0) != null;
}

pub const EditOp = enum(u2) {
    equal,
    delete,
    insert,
};

pub const LineDiff = struct {
    ops: []EditOp,
    insertions: usize,
    deletions: usize,

    pub fn deinit(self: *LineDiff, allocator: std.mem.Allocator) void {
        allocator.free(self.ops);
        self.ops = &.{};
    }
};

/// Splits `data` into line slices preserving trailing `\n`. Caller frees returned slice with `allocator`.
pub fn splitLines(allocator: std.mem.Allocator, data: []const u8) ![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    errdefer lines.deinit(allocator);
    var pos: usize = 0;
    while (pos < data.len) {
        if (lines.items.len >= max_diff_lines) return error.DiffTooLarge;
        const nl = std.mem.findScalarPos(u8, data, pos, '\n');
        const end = if (nl) |idx| idx + 1 else data.len;
        try lines.append(allocator, data[pos..end]);
        pos = end;
    }
    return lines.toOwnedSlice(allocator);
}

/// Computes an iterative, bounded Myers O(ND) edit script between `old_lines` and `new_lines`.
/// Falls back to delete-all + insert-all on the differing core if edit distance exceeds `max_edit_distance`.
/// Caller releases the result via `LineDiff.deinit`.
pub fn diffLines(
    allocator: std.mem.Allocator,
    old_lines: []const []const u8,
    new_lines: []const []const u8,
) !LineDiff {
    if (old_lines.len > max_diff_lines or new_lines.len > max_diff_lines) return error.DiffTooLarge;

    var prefix: usize = 0;
    const min_len = @min(old_lines.len, new_lines.len);
    while (prefix < min_len and std.mem.eql(u8, old_lines[prefix], new_lines[prefix])) {
        prefix += 1;
    }

    var suffix: usize = 0;
    const max_suffix = min_len - prefix;
    while (suffix < max_suffix and
        std.mem.eql(u8, old_lines[old_lines.len - 1 - suffix], new_lines[new_lines.len - 1 - suffix]))
    {
        suffix += 1;
    }

    const a = old_lines[prefix .. old_lines.len - suffix];
    const b = new_lines[prefix .. new_lines.len - suffix];

    if (a.len == 0 or b.len == 0) {
        const total = try std.math.add(usize, try std.math.add(usize, prefix, suffix), try std.math.add(usize, a.len, b.len));
        const ops = try allocator.alloc(EditOp, total);
        @memset(ops[0..prefix], .equal);
        var pos = prefix;
        if (a.len > 0) {
            @memset(ops[pos..][0..a.len], .delete);
            pos += a.len;
        }
        if (b.len > 0) {
            @memset(ops[pos..][0..b.len], .insert);
            pos += b.len;
        }
        @memset(ops[pos..][0..suffix], .equal);
        return .{ .ops = ops, .insertions = b.len, .deletions = a.len };
    }

    const n = a.len;
    const m = b.len;
    const sum_nm = try std.math.add(usize, n, m);
    const max_d = @min(max_edit_distance, sum_nm);

    const hash_threshold: usize = 32;
    const hashes: ?struct { old: []u64, new: []u64 } = if (sum_nm >= hash_threshold) blk: {
        const oh = try allocator.alloc(u64, n);
        errdefer allocator.free(oh);
        const nh = try allocator.alloc(u64, m);
        for (a, oh) |line, *h| h.* = std.hash.Wyhash.hash(0, line);
        for (b, nh) |line, *h| h.* = std.hash.Wyhash.hash(0, line);
        break :blk .{ .old = oh, .new = nh };
    } else null;
    defer if (hashes) |h| {
        allocator.free(h.new);
        allocator.free(h.old);
    };

    // Triangular trace array: depth `d` stores `d + 1` values at offset `d * (d + 1) / 2`.
    var trace: std.ArrayList(u32) = .empty;
    defer trace.deinit(allocator);

    var found_d: ?usize = null;
    for (0..max_d + 1) |d| {
        const cur_base = trace.items.len;
        try trace.resize(allocator, try std.math.add(usize, cur_base, d + 1));
        if (d == 0) {
            var x: usize = 0;
            if (hashes) |h| {
                while (x < n and x < m and h.old[x] == h.new[x] and std.mem.eql(u8, a[x], b[x])) x += 1;
            } else {
                while (x < n and x < m and std.mem.eql(u8, a[x], b[x])) x += 1;
            }
            trace.items[0] = std.math.cast(u32, x) orelse return error.DiffTooLarge;
            if (x >= n and x >= m) {
                found_d = 0;
                break;
            }
            continue;
        }

        const prev_base = cur_base - d;
        for (0..d + 1) |s| {
            var x: usize = if (s == 0 or (s < d and trace.items[prev_base + s - 1] < trace.items[prev_base + s]))
                trace.items[prev_base + s]
            else
                @as(usize, trace.items[prev_base + s - 1]) + 1;
            // k = 2 * s - d, y = x - k = x + d - 2 * s
            const x_plus_d = try std.math.add(usize, x, d);
            const two_s = s * 2;
            if (x_plus_d < two_s) {
                trace.items[cur_base + s] = std.math.cast(u32, x) orelse return error.DiffTooLarge;
                continue;
            }
            var y = x_plus_d - two_s;
            if (hashes) |h| {
                while (x < n and y < m and h.old[x] == h.new[y] and std.mem.eql(u8, a[x], b[y])) {
                    x += 1;
                    y += 1;
                }
            } else {
                while (x < n and y < m and std.mem.eql(u8, a[x], b[y])) {
                    x += 1;
                    y += 1;
                }
            }
            trace.items[cur_base + s] = std.math.cast(u32, x) orelse return error.DiffTooLarge;
            if (x >= n and y >= m) {
                found_d = d;
                break;
            }
        }
        if (found_d != null) break;
    }

    if (found_d) |final_d| {
        var rev_core: std.ArrayList(EditOp) = .empty;
        defer rev_core.deinit(allocator);
        try rev_core.ensureTotalCapacity(allocator, sum_nm);

        var x = n;
        var y = m;
        var insertions: usize = 0;
        var deletions: usize = 0;

        var d = final_d;
        while (d > 0) : (d -= 1) {
            const x_i = std.math.cast(i64, x) orelse return error.DiffTooLarge;
            const y_i = std.math.cast(i64, y) orelse return error.DiffTooLarge;
            const d_i = std.math.cast(i64, d) orelse return error.DiffTooLarge;
            const k_i = x_i - y_i;
            const s_i = try std.math.divExact(i64, k_i + d_i, 2);
            const s = std.math.cast(usize, s_i) orelse return error.DiffTooLarge;

            const prev_base = (d - 1) * d / 2;
            const from_insert = (s == 0 or (s < d and trace.items[prev_base + s - 1] < trace.items[prev_base + s]));
            const prev_x: usize = if (from_insert) trace.items[prev_base + s] else trace.items[prev_base + s - 1];
            const prev_k_i = if (from_insert) k_i + 1 else k_i - 1;
            const prev_y = std.math.cast(usize, @as(i64, @intCast(prev_x)) - prev_k_i) orelse return error.DiffTooLarge;

            const mid_x = if (from_insert) prev_x else prev_x + 1;
            const mid_y = if (from_insert) prev_y + 1 else prev_y;

            while (x > mid_x and y > mid_y) {
                try rev_core.append(allocator, .equal);
                x -= 1;
                y -= 1;
            }
            if (from_insert) {
                try rev_core.append(allocator, .insert);
                insertions += 1;
                y -= 1;
            } else {
                try rev_core.append(allocator, .delete);
                deletions += 1;
                x -= 1;
            }
        }
        while (x > 0 and y > 0) {
            try rev_core.append(allocator, .equal);
            x -= 1;
            y -= 1;
        }

        std.mem.reverse(EditOp, rev_core.items);

        const total = try std.math.add(usize, try std.math.add(usize, prefix, suffix), rev_core.items.len);
        const ops = try allocator.alloc(EditOp, total);
        @memset(ops[0..prefix], .equal);
        @memcpy(ops[prefix..][0..rev_core.items.len], rev_core.items);
        @memset(ops[prefix + rev_core.items.len ..][0..suffix], .equal);
        return .{ .ops = ops, .insertions = insertions, .deletions = deletions };
    }

    // Fallback when edit distance exceeds `max_edit_distance`: delete all `a`, insert all `b`.
    const total = try std.math.add(usize, try std.math.add(usize, prefix, suffix), sum_nm);
    const ops = try allocator.alloc(EditOp, total);
    @memset(ops[0..prefix], .equal);
    @memset(ops[prefix..][0..n], .delete);
    @memset(ops[prefix + n ..][0..m], .insert);
    @memset(ops[prefix + n + m ..][0..suffix], .equal);
    return .{ .ops = ops, .insertions = m, .deletions = n };
}

fn writeHunkRange(writer: *std.Io.Writer, sign: u8, start_line: usize, count: usize) !void {
    const reported_start = if (count == 0) start_line -| 1 else start_line;
    if (count == 1) {
        try writer.print("{c}{d}", .{ sign, reported_start });
    } else {
        try writer.print("{c}{d},{d}", .{ sign, reported_start, count });
    }
}

fn writeDiffLine(writer: *std.Io.Writer, prefix: u8, line: []const u8) !void {
    try writer.writeByte(prefix);
    try writer.writeAll(line);
    if (line.len == 0 or line[line.len - 1] != '\n') {
        try writer.writeAll("\n\\ No newline at end of file\n");
    }
}

const TrimmedBytes = struct {
    old_slice: []const u8,
    new_slice: []const u8,
    old_prefix: []const u8,
    line_offset: usize,
};

fn findDiffFast(a: []const u8, b: []const u8) ?usize {
    const n = @min(a.len, b.len);
    var i: usize = 0;
    while (i + 16 <= n) : (i += 16) {
        const va: @Vector(16, u8) = a[i..][0..16].*;
        const vb: @Vector(16, u8) = b[i..][0..16].*;
        const diff_mask: u16 = ~@as(u16, @bitCast(va == vb));
        if (diff_mask != 0) return i + @as(usize, @ctz(diff_mask));
    }
    while (i < n) : (i += 1) {
        if (a[i] != b[i]) return i;
    }
    if (a.len != b.len) return n;
    return null;
}

fn trimCommonBytes(old_data: []const u8, new_data: []const u8, context_lines: usize) TrimmedBytes {
    const first_diff = findDiffFast(old_data, new_data) orelse {
        return .{ .old_slice = &.{}, .new_slice = &.{}, .old_prefix = &.{}, .line_offset = 0 };
    };
    var start = first_diff;
    var backs: usize = 0;
    while (start > 0) {
        if (old_data[start - 1] == '\n') {
            if (backs == context_lines) break;
            backs += 1;
        }
        start -= 1;
    }
    const line_offset = if (context_lines > 0 and start > 0)
        std.mem.countScalar(u8, old_data[0..start], '\n')
    else
        0;

    var old_end = old_data.len;
    var new_end = new_data.len;
    while (old_end - start >= 16 and new_end - start >= 16) {
        const a: @Vector(16, u8) = old_data[old_end - 16 ..][0..16].*;
        const b: @Vector(16, u8) = new_data[new_end - 16 ..][0..16].*;
        if (!@reduce(.And, a == b)) break;
        old_end -= 16;
        new_end -= 16;
    }
    while (old_end > start and new_end > start and old_data[old_end - 1] == new_data[new_end - 1]) {
        old_end -= 1;
        new_end -= 1;
    }
    var fwds: usize = 0;
    while (old_end < old_data.len and new_end < new_data.len) {
        const ch = old_data[old_end];
        old_end += 1;
        new_end += 1;
        if (ch == '\n') {
            if (fwds > context_lines) break;
            fwds += 1;
        }
    }
    return .{
        .old_slice = old_data[start..old_end],
        .new_slice = new_data[start..new_end],
        .old_prefix = old_data[0..start],
        .line_offset = line_offset,
    };
}

fn findHunkContextInPrefix(prefix: []const u8) ?[]const u8 {
    var end = prefix.len;
    while (end > 0) {
        if (prefix[end - 1] == '\n') end -= 1;
        const line_start = if (std.mem.findScalarLast(u8, prefix[0..end], '\n')) |nl| nl + 1 else 0;
        const line = std.mem.trimEnd(u8, prefix[line_start..end], "\r\n");
        if (line.len > 0) {
            const c = line[0];
            if (std.ascii.isAlphabetic(c) or c == '_' or c == '$') {
                return line[0..@min(line.len, 80)];
            }
        }
        end = line_start;
    }
    return null;
}

fn findHunkContext(old_lines: []const []const u8, start_idx: usize, old_prefix: []const u8) ?[]const u8 {
    var i = start_idx;
    while (i > 0) {
        i -= 1;
        const raw = old_lines[i];
        const line = std.mem.trimEnd(u8, raw, "\r\n");
        if (line.len == 0) continue;
        const c = line[0];
        if (std.ascii.isAlphabetic(c) or c == '_' or c == '$') {
            return line[0..@min(line.len, 80)];
        }
    }
    return findHunkContextInPrefix(old_prefix);
}

/// Emits unified diff hunks (3 lines of context) for `ops` over `old_lines` and `new_lines`.
pub fn writeUnifiedHunks(
    writer: *std.Io.Writer,
    old_lines: []const []const u8,
    new_lines: []const []const u8,
    ops: []const EditOp,
) !void {
    return writeUnifiedHunksWithOffset(writer, old_lines, new_lines, ops, 0, &.{});
}

pub fn writeUnifiedHunksWithOffset(
    writer: *std.Io.Writer,
    old_lines: []const []const u8,
    new_lines: []const []const u8,
    ops: []const EditOp,
    line_offset: usize,
    old_prefix: []const u8,
) !void {
    const context: usize = 3;
    var op_idx: usize = 0;
    var old_pos: usize = 0;
    var new_pos: usize = 0;

    while (op_idx < ops.len) {
        // Advance to next change.
        while (op_idx < ops.len and ops[op_idx] == .equal) {
            op_idx += 1;
            old_pos += 1;
            new_pos += 1;
        }
        if (op_idx >= ops.len) break;

        const lead = @min(context, op_idx);
        const hunk_start = op_idx - lead;
        const hunk_old_start_0 = old_pos - lead;
        const hunk_new_start_0 = new_pos - lead;

        // Extend hunk across changes separated by at most `2 * context` equal lines.
        var scan = op_idx;
        var scan_old = old_pos;
        var scan_new = new_pos;
        var hunk_end = op_idx;
        var end_old = old_pos;
        var end_new = new_pos;

        while (scan < ops.len) {
            if (ops[scan] != .equal) {
                while (scan < ops.len and ops[scan] != .equal) {
                    if (ops[scan] == .delete) scan_old += 1 else scan_new += 1;
                    scan += 1;
                }
                hunk_end = scan;
                end_old = scan_old;
                end_new = scan_new;
            } else {
                const eq_start = scan;
                while (scan < ops.len and ops[scan] == .equal) {
                    scan += 1;
                    scan_old += 1;
                    scan_new += 1;
                }
                const eq_len = scan - eq_start;
                if (scan < ops.len and eq_len <= context * 2) {
                    continue;
                }
                const trail = @min(context, eq_len);
                hunk_end = eq_start + trail;
                end_old = end_old + trail;
                end_new = end_new + trail;
                break;
            }
        }

        var old_count: usize = 0;
        var new_count: usize = 0;
        for (ops[hunk_start..hunk_end]) |op| {
            switch (op) {
                .equal => {
                    old_count += 1;
                    new_count += 1;
                },
                .delete => old_count += 1,
                .insert => new_count += 1,
            }
        }

        try writer.writeAll("@@ ");
        try writeHunkRange(writer, '-', line_offset + hunk_old_start_0 + 1, old_count);
        try writer.writeByte(' ');
        try writeHunkRange(writer, '+', line_offset + hunk_new_start_0 + 1, new_count);
        try writer.writeAll(" @@");
        if (findHunkContext(old_lines, hunk_old_start_0, old_prefix)) |ctx_line| {
            try writer.writeByte(' ');
            try writer.writeAll(ctx_line);
        }
        try writer.writeByte('\n');

        var oi = hunk_old_start_0;
        var ni = hunk_new_start_0;
        for (ops[hunk_start..hunk_end]) |op| {
            switch (op) {
                .equal => {
                    try writeDiffLine(writer, ' ', old_lines[oi]);
                    oi += 1;
                    ni += 1;
                },
                .delete => {
                    try writeDiffLine(writer, '-', old_lines[oi]);
                    oi += 1;
                },
                .insert => {
                    try writeDiffLine(writer, '+', new_lines[ni]);
                    ni += 1;
                },
            }
        }

        op_idx = hunk_end;
        old_pos = end_old;
        new_pos = end_new;
    }
}

pub const FileDiffInput = struct {
    path: []const u8,
    old_path: ?[]const u8 = null,
    rename_score: u8 = 0,
    old_mode: ?u32,
    new_mode: ?u32,
    old_oid: objects.Oid,
    new_oid: objects.Oid,
    old_data: []const u8,
    new_data: []const u8,
    ignore_all_space: bool = false,
};

/// Emits a complete Git unified diff section for a single file.
pub const FileDiffStats = struct {
    emitted: bool = true,
    is_binary: bool = false,
    insertions: usize = 0,
    deletions: usize = 0,
};

pub fn writeFileDiff(
    allocator: std.mem.Allocator,
    file: FileDiffInput,
    quote_path: bool,
    writer: *std.Io.Writer,
) !void {
    _ = try writeFileDiffWithStats(allocator, file, quote_path, writer);
}

fn lineStripSpace(allocator: std.mem.Allocator, lines: []const []const u8) ![][]u8 {
    var out = try allocator.alloc([]u8, lines.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |s| allocator.free(s);
        allocator.free(out);
    }
    for (lines, 0..) |line, i| {
        out[i] = try stripAllSpaceAlloc(allocator, line);
        filled = i + 1;
    }
    return out;
}

pub fn writeFileDiffWithStats(
    allocator: std.mem.Allocator,
    file: FileDiffInput,
    quote_path: bool,
    writer: *std.Io.Writer,
) !FileDiffStats {
    const src_path = file.old_path orelse file.path;
    const is_rename = file.rename_score > 0 and file.old_path != null;
    const content_changed = !std.mem.eql(u8, &file.old_oid, &file.new_oid);
    const is_bin = content_changed and (isBinary(file.old_data) or isBinary(file.new_data));

    var ws_identical = false;
    if (file.ignore_all_space and content_changed and !is_bin) {
        const oc = try stripAllSpaceAlloc(allocator, file.old_data);
        defer allocator.free(oc);
        const nc = try stripAllSpaceAlloc(allocator, file.new_data);
        defer allocator.free(nc);
        ws_identical = std.mem.eql(u8, oc, nc);
        // When -w is set on an ordinary modification whose whitespace-stripped text is identical, omit it.
        if (ws_identical and !is_rename and file.old_mode != null and file.new_mode != null and file.old_mode == file.new_mode) {
            return .{ .emitted = false };
        }
    }

    try writer.writeAll("diff --git ");
    try writePrefixedPath(writer, "a/", src_path, quote_path);
    try writer.writeByte(' ');
    try writePrefixedPath(writer, "b/", file.path, quote_path);
    try writer.writeByte('\n');

    const old_hex = objects.formatOid(file.old_oid);
    const new_hex = objects.formatOid(file.new_oid);

    if (is_rename) {
        if (file.old_mode) |om| {
            if (file.new_mode) |nm| {
                if (om != nm) {
                    try writer.print("old mode {o:0>6}\nnew mode {o:0>6}\n", .{ om, nm });
                }
            }
        }
        try writer.print("similarity index {d}%\n", .{file.rename_score});
        try writer.writeAll("rename from ");
        try writePath(writer, src_path, quote_path);
        try writer.writeByte('\n');
        try writer.writeAll("rename to ");
        try writePath(writer, file.path, quote_path);
        try writer.writeByte('\n');
        if (content_changed) {
            const om = file.old_mode orelse 0o100644;
            const nm = file.new_mode orelse 0o100644;
            if (om == nm) {
                try writer.print("index {s}..{s} {o:0>6}\n", .{ old_hex[0..7], new_hex[0..7], om });
            } else {
                try writer.print("index {s}..{s}\n", .{ old_hex[0..7], new_hex[0..7] });
            }
        }
    } else if (file.old_mode == null) {
        const mode = file.new_mode orelse 0o100644;
        try writer.print("new file mode {o:0>6}\n", .{mode});
        try writer.print("index {s}..{s}\n", .{ old_hex[0..7], new_hex[0..7] });
    } else if (file.new_mode == null) {
        const mode = file.old_mode orelse 0o100644;
        try writer.print("deleted file mode {o:0>6}\n", .{mode});
        try writer.print("index {s}..{s}\n", .{ old_hex[0..7], new_hex[0..7] });
    } else {
        const om = file.old_mode orelse 0o100644;
        const nm = file.new_mode orelse 0o100644;
        if (om != nm) {
            try writer.print("old mode {o:0>6}\nnew mode {o:0>6}\n", .{ om, nm });
            if (content_changed) {
                try writer.print("index {s}..{s}\n", .{ old_hex[0..7], new_hex[0..7] });
            }
        } else {
            try writer.print("index {s}..{s} {o:0>6}\n", .{ old_hex[0..7], new_hex[0..7], om });
        }
    }

    if (!content_changed or ws_identical) return .{};
    if (file.old_data.len == 0 and file.new_data.len == 0) return .{};

    if (is_bin) {
        try writer.writeAll("Binary files ");
        if (file.old_mode == null) {
            try writer.writeAll("/dev/null");
        } else {
            try writePrefixedPath(writer, "a/", src_path, quote_path);
        }
        try writer.writeAll(" and ");
        if (file.new_mode == null) {
            try writer.writeAll("/dev/null");
        } else {
            try writePrefixedPath(writer, "b/", file.path, quote_path);
        }
        try writer.writeAll(" differ\n");
        return .{ .is_binary = true };
    }

    if (file.ignore_all_space) {
        const old_lines = try splitLines(allocator, file.old_data);
        defer allocator.free(old_lines);
        const new_lines = try splitLines(allocator, file.new_data);
        defer allocator.free(new_lines);
        const old_stripped = try lineStripSpace(allocator, old_lines);
        defer {
            for (old_stripped) |s| allocator.free(s);
            allocator.free(old_stripped);
        }
        const new_stripped = try lineStripSpace(allocator, new_lines);
        defer {
            for (new_stripped) |s| allocator.free(s);
            allocator.free(new_stripped);
        }
        const old_keys = try allocator.alloc([]const u8, old_stripped.len);
        defer allocator.free(old_keys);
        for (old_stripped, 0..) |s, i| old_keys[i] = s;
        const new_keys = try allocator.alloc([]const u8, new_stripped.len);
        defer allocator.free(new_keys);
        for (new_stripped, 0..) |s, i| new_keys[i] = s;
        var line_diff = try diffLines(allocator, old_keys, new_keys);
        defer line_diff.deinit(allocator);
        if (line_diff.insertions == 0 and line_diff.deletions == 0) return .{};
        try writer.writeAll("--- ");
        if (file.old_mode == null) {
            try writer.writeAll("/dev/null\n");
        } else {
            try writePrefixedPath(writer, "a/", src_path, quote_path);
            try writer.writeByte('\n');
        }
        try writer.writeAll("+++ ");
        if (file.new_mode == null) {
            try writer.writeAll("/dev/null\n");
        } else {
            try writePrefixedPath(writer, "b/", file.path, quote_path);
            try writer.writeByte('\n');
        }
        try writeUnifiedHunksWithOffset(writer, old_lines, new_lines, line_diff.ops, 0, &.{});
        return .{
            .is_binary = false,
            .insertions = line_diff.insertions,
            .deletions = line_diff.deletions,
        };
    }

    try writer.writeAll("--- ");
    if (file.old_mode == null) {
        try writer.writeAll("/dev/null\n");
    } else {
        try writePrefixedPath(writer, "a/", src_path, quote_path);
        try writer.writeByte('\n');
    }
    try writer.writeAll("+++ ");
    if (file.new_mode == null) {
        try writer.writeAll("/dev/null\n");
    } else {
        try writePrefixedPath(writer, "b/", file.path, quote_path);
        try writer.writeByte('\n');
    }

    const trimmed = trimCommonBytes(file.old_data, file.new_data, 3);
    const old_lines = try splitLines(allocator, trimmed.old_slice);
    defer allocator.free(old_lines);
    const new_lines = try splitLines(allocator, trimmed.new_slice);
    defer allocator.free(new_lines);

    var line_diff = try diffLines(allocator, old_lines, new_lines);
    defer line_diff.deinit(allocator);

    try writeUnifiedHunksWithOffset(writer, old_lines, new_lines, line_diff.ops, trimmed.line_offset, trimmed.old_prefix);
    return .{
        .is_binary = false,
        .insertions = line_diff.insertions,
        .deletions = line_diff.deletions,
    };
}

/// Reads a worktree file or symlink target without following parent symlinks.
/// Caller frees the returned bytes with `repo.allocator`.
fn readWorktreeBytes(repo: Repo, dir_cache: *worktree.DirCache, path: []const u8, mode: u32) ![]u8 {
    const p = try dir_cache.resolveParent(path);
    if (mode == 0o120000) {
        var link_buf: [max_path_len]u8 = undefined;
        const n = try p.dir.readLink(repo.io, p.name, &link_buf);
        return repo.allocator.dupe(u8, link_buf[0..n]);
    }
    const file = try p.dir.openFile(repo.io, p.name, .{});
    defer file.close(repo.io);
    var read_buf: [16384]u8 = undefined;
    var reader = file.reader(repo.io, &read_buf);
    return reader.interface.allocRemaining(repo.allocator, .limited(objects.max_object_bytes));
}

fn loadBlobBytes(repo: Repo, oid: objects.Oid) ![]u8 {
    const obj = try repo.object(oid);
    errdefer repo.allocator.free(obj.data);
    if (obj.kind != .blob) return error.InvalidObject;
    return obj.data;
}

fn loadTreeEntryBytes(repo: Repo, mode: ?u32, oid: objects.Oid) ![]u8 {
    if (mode == 0o160000) {
        const hex = objects.formatOid(oid);
        return repo.allocator.print("Subproject commit {s}\n", .{&hex});
    }
    return loadBlobBytes(repo, oid);
}

const max_tree_depth: usize = 256;

pub const TreeChange = struct {
    path: []const u8,
    old_path: ?[]const u8 = null,
    rename_score: u8 = 0,
    old_mode: ?u32,
    new_mode: ?u32,
    old_oid: objects.Oid,
    new_oid: objects.Oid,
    /// The new side is the index entry, not the worktree file.
    from_index: bool = false,
};

const RawTreeEntry = struct {
    mode: u32,
    name: []const u8,
    oid: objects.Oid,
    is_tree: bool,
};

const TreeDiffFrame = struct {
    prefix: []u8,
    old_tree: ?objects.Oid,
    new_tree: ?objects.Oid,
    depth: usize,
};

fn compareGitTreeEntries(
    a_name: []const u8,
    a_is_tree: bool,
    b_name: []const u8,
    b_is_tree: bool,
) std.math.Order {
    const min_len = @min(a_name.len, b_name.len);
    const cmp = std.mem.order(u8, a_name[0..min_len], b_name[0..min_len]);
    if (cmp != .eq) return cmp;
    if (a_name.len == b_name.len) {
        if (a_is_tree == b_is_tree) return .eq;
        return if (a_is_tree) .gt else .lt;
    }
    if (a_name.len < b_name.len) {
        if (!a_is_tree) return .lt;
        return std.math.order(@as(u8, '/'), b_name[min_len]);
    }
    if (!b_is_tree) return .gt;
    return std.math.order(a_name[min_len], @as(u8, '/'));
}

fn findTreeSpaceFast(data: []const u8) ?usize {
    const limit = @min(data.len, 8);
    var i: usize = 0;
    while (i < limit) : (i += 1) {
        if (data[i] == ' ') return i;
    }
    return null;
}

fn parseOctalModeFast(text: []const u8) !u32 {
    if (text.len == 0 or text.len > 7) return error.InvalidTree;
    var val: u32 = 0;
    for (text) |c| {
        if (c < '0' or c > '7') return error.InvalidTree;
        val = (val << 3) | @as(u32, c - '0');
    }
    return val;
}

fn commonPrefixLenSimd(a: []const u8, b: []const u8) usize {
    const limit = @min(a.len, b.len);
    const Vec = @Vector(16, u8);
    var i: usize = 0;
    while (i + 16 <= limit) : (i += 16) {
        const va: Vec = a[i..][0..16].*;
        const vb: Vec = b[i..][0..16].*;
        const diff_mask = va != vb;
        if (@reduce(.Or, diff_mask)) {
            const bits: u16 = @bitCast(diff_mask);
            return i + @ctz(bits);
        }
    }
    while (i < limit and a[i] == b[i]) : (i += 1) {}
    return i;
}

fn skipIdenticalTreePrefix(old_bytes: []const u8, new_bytes: []const u8) usize {
    if (old_bytes.len == 0 or new_bytes.len == 0) return 0;
    const diff_pos = commonPrefixLenSimd(old_bytes, new_bytes);
    if (diff_pos < 23) return 0;
    var pos: usize = 0;
    var steps: usize = 0;
    while (pos < diff_pos and steps < worktree.max_entries) : (steps += 1) {
        const zero = std.mem.findScalarPos(u8, old_bytes, pos, 0) orelse break;
        const next_pos = zero + 21;
        if (next_pos > diff_pos) break;
        pos = next_pos;
    }
    return pos;
}

fn nextTreeEntry(data: []const u8, pos: *usize) !?RawTreeEntry {
    if (pos.* >= data.len) return null;
    const rest = data[pos.*..];
    const space = findTreeSpaceFast(rest) orelse return error.InvalidTree;
    const zero = std.mem.findScalarPos(u8, rest, space + 1, 0) orelse return error.InvalidTree;
    if (rest.len - zero - 1 < 20) return error.InvalidTree;
    const mode = try parseOctalModeFast(rest[0..space]);
    const name = rest[space + 1 .. zero];
    if (std.mem.findScalar(u8, name, '/') != null or !worktree.validPath(name)) {
        return error.UnsafeTreePath;
    }
    const is_tree = switch (mode) {
        0o40000 => true,
        0o100644, 0o100755, 0o120000, 0o160000 => false,
        else => return error.UnsupportedTreeMode,
    };
    const oid: objects.Oid = rest[zero + 1 ..][0..20].*;
    pos.* += zero + 21;
    return .{
        .mode = mode,
        .name = name,
        .oid = oid,
        .is_tree = is_tree,
    };
}

/// Bounded direct-mapped cache of decoded tree object payloads for multi-commit tree diffs.
/// Caller releases all cached buffers with `deinit`.
pub const TreeByteCache = struct {
    const slot_count: usize = 256;
    const max_total_bytes: usize = 4 * 1024 * 1024;
    const max_entry_bytes: usize = 512 * 1024;

    const Slot = struct {
        valid: bool = false,
        oid: objects.Oid = @splat(0),
        data: []u8 = &.{},
    };

    slots: [slot_count]Slot = @splat(.{}),
    total_bytes: usize = 0,

    pub const init: TreeByteCache = .{};

    pub fn deinit(self: *TreeByteCache, allocator: std.mem.Allocator) void {
        for (&self.slots) |*slot| {
            if (slot.valid) {
                allocator.free(slot.data);
                slot.* = .{};
            }
        }
        self.total_bytes = 0;
    }

    fn slotIndex(oid: objects.Oid) usize {
        const h = std.mem.readInt(u32, oid[0..4], .little);
        return @as(usize, h) & (slot_count - 1);
    }

    const Loaded = struct {
        bytes: []const u8,
        owned: bool,
        pinned_slot: ?usize,
    };

    fn getOrLoad(
        self: *TreeByteCache,
        repo: Repo,
        oid: objects.Oid,
        pinned_slot: ?usize,
    ) !Loaded {
        const idx = slotIndex(oid);
        const slot = &self.slots[idx];
        if (slot.valid and std.mem.eql(u8, &slot.oid, &oid)) {
            return .{ .bytes = slot.data, .owned = false, .pinned_slot = idx };
        }
        const data = try loadTreeBytes(repo, oid);
        errdefer repo.allocator.free(data);

        if (data.len > max_entry_bytes or (if (pinned_slot) |ps| ps == idx else false)) {
            return .{ .bytes = data, .owned = true, .pinned_slot = null };
        }
        const existing_len: usize = if (slot.valid) slot.data.len else 0;
        if (data.len > max_total_bytes - (self.total_bytes - existing_len)) {
            var i: usize = 1;
            while (i < slot_count) : (i += 1) {
                if (data.len <= max_total_bytes - (self.total_bytes - existing_len)) break;
                const pos = (idx + i) & (slot_count - 1);
                if (if (pinned_slot) |ps| ps == pos else false) continue;
                const ev = &self.slots[pos];
                if (ev.valid) {
                    self.total_bytes -= ev.data.len;
                    repo.allocator.free(ev.data);
                    ev.* = .{};
                }
            }
        }
        const existing_after: usize = if (slot.valid) slot.data.len else 0;
        if (data.len > max_total_bytes - (self.total_bytes - existing_after)) {
            return .{ .bytes = data, .owned = true, .pinned_slot = null };
        }
        if (slot.valid) {
            self.total_bytes -= slot.data.len;
            repo.allocator.free(slot.data);
        }
        slot.* = .{ .valid = true, .oid = oid, .data = data };
        self.total_bytes += data.len;
        return .{ .bytes = data, .owned = false, .pinned_slot = idx };
    }
};

fn loadTreeBytes(repo: Repo, oid: objects.Oid) ![]u8 {
    const obj = try repo.object(oid);
    errdefer repo.allocator.free(obj.data);
    if (obj.kind != .tree) return error.InvalidTree;
    return obj.data;
}

fn formatChildPath(buf: []u8, prefix: []const u8, name: []const u8) ![]const u8 {
    return std.mem.print(buf, "{s}{s}{s}", .{
        prefix,
        if (prefix.len == 0) "" else "/",
        name,
    }) catch return error.UnsafeTreePath;
}

fn pushTreeFrame(
    allocator: std.mem.Allocator,
    stack: *std.ArrayList(TreeDiffFrame),
    prefix: []const u8,
    old_tree: ?objects.Oid,
    new_tree: ?objects.Oid,
    depth: usize,
) !void {
    const copy = try allocator.dupe(u8, prefix);
    errdefer allocator.free(copy);
    try stack.append(allocator, .{
        .prefix = copy,
        .old_tree = old_tree,
        .new_tree = new_tree,
        .depth = depth,
    });
}

fn appendTreeChange(
    allocator: std.mem.Allocator,
    changes: *std.ArrayList(TreeChange),
    path: []const u8,
    old_mode: ?u32,
    new_mode: ?u32,
    old_oid: objects.Oid,
    new_oid: objects.Oid,
) !void {
    const copy = try allocator.dupe(u8, path);
    errdefer allocator.free(copy);
    try changes.append(allocator, .{
        .path = copy,
        .old_mode = old_mode,
        .new_mode = new_mode,
        .old_oid = old_oid,
        .new_oid = new_oid,
    });
}

fn treeChangeLess(_: void, a: TreeChange, b: TreeChange) bool {
    return std.mem.order(u8, a.path, b.path) == .lt;
}

fn resolveCommitTreeOid(repo: Repo, rev_oid: objects.Oid) !objects.Oid {
    if (std.mem.eql(u8, &rev_oid, &Repo.empty_tree_oid)) return rev_oid;
    if (try repo.commitGraphLookup(rev_oid)) |meta| {
        return meta.tree;
    }
    var cur_oid = rev_oid;
    var depth: usize = 0;
    while (depth < 16) : (depth += 1) {
        const obj = try repo.object(cur_oid);
        defer repo.allocator.free(obj.data);
        switch (obj.kind) {
            .tree => return cur_oid,
            .commit => {
                var header: graph.CommitHeader = undefined;
                try graph.parseCommitHeader(obj.data, &header);
                return header.tree;
            },
            .tag => {
                if (!std.mem.startsWith(u8, obj.data, "object ") or obj.data.len < 48 or obj.data[47] != '\n') return error.InvalidObject;
                cur_oid = try objects.parseOid(obj.data[7..47]);
            },
            .blob => return error.NotCommit,
        }
    }
    return error.NotCommit;
}

/// Releases changes returned by `diffTreeObjects`.
pub fn freeTreeChanges(allocator: std.mem.Allocator, changes: []TreeChange) void {
    for (changes) |ch| allocator.free(ch.path);
    allocator.free(changes);
}

fn diffTreeObjectsImpl(
    repo: Repo,
    old_tree_oid: ?objects.Oid,
    new_tree_oid: ?objects.Oid,
    pathspecs: *const Pathspecs,
    changes_out: ?*std.ArrayList(TreeChange),
    tree_cache: ?*TreeByteCache,
) !bool {
    if (old_tree_oid == null and new_tree_oid == null) return false;
    if (old_tree_oid) |old_oid| {
        if (new_tree_oid) |new_oid| {
            if (std.mem.eql(u8, &old_oid, &new_oid)) return false;
        }
    }

    var stack: std.ArrayList(TreeDiffFrame) = .empty;
    defer {
        for (stack.items) |item| repo.allocator.free(item.prefix);
        stack.deinit(repo.allocator);
    }
    try pushTreeFrame(repo.allocator, &stack, "", old_tree_oid, new_tree_oid, 0);

    var visited_entries: usize = 0;
    var path_buf: [max_path_len]u8 = undefined;

    while (stack.pop()) |frame| {
        defer repo.allocator.free(frame.prefix);

        if (frame.old_tree) |old_oid| {
            if (frame.new_tree) |new_oid| {
                if (std.mem.eql(u8, &old_oid, &new_oid)) continue;
            }
        }

        const old_loaded: TreeByteCache.Loaded = if (frame.old_tree) |oid|
            if (tree_cache) |cache|
                try cache.getOrLoad(repo, oid, null)
            else
                .{ .bytes = try loadTreeBytes(repo, oid), .owned = true, .pinned_slot = null }
        else
            .{ .bytes = &.{}, .owned = false, .pinned_slot = null };
        defer if (old_loaded.owned) repo.allocator.free(old_loaded.bytes);

        const new_loaded: TreeByteCache.Loaded = if (frame.new_tree) |oid|
            if (tree_cache) |cache|
                try cache.getOrLoad(repo, oid, old_loaded.pinned_slot)
            else
                .{ .bytes = try loadTreeBytes(repo, oid), .owned = true, .pinned_slot = null }
        else
            .{ .bytes = &.{}, .owned = false, .pinned_slot = null };
        defer if (new_loaded.owned) repo.allocator.free(new_loaded.bytes);

        const old_bytes: []const u8 = old_loaded.bytes;
        const new_bytes: []const u8 = new_loaded.bytes;
        const skip = skipIdenticalTreePrefix(old_bytes, new_bytes);
        var old_pos: usize = skip;
        var new_pos: usize = skip;
        var old_cur = try nextTreeEntry(old_bytes, &old_pos);
        var new_cur = try nextTreeEntry(new_bytes, &new_pos);

        while (old_cur != null or new_cur != null) {
            if (visited_entries >= worktree.max_entries) return error.TooManyFiles;
            visited_entries += 1;

            const Side = enum { both, old_only, new_only };
            const side: Side = if (old_cur) |oe| blk: {
                if (new_cur) |ne| {
                    break :blk switch (compareGitTreeEntries(oe.name, oe.is_tree, ne.name, ne.is_tree)) {
                        .eq => .both,
                        .lt => .old_only,
                        .gt => .new_only,
                    };
                }
                break :blk .old_only;
            } else .new_only;

            switch (side) {
                .both => {
                    const oe = old_cur orelse return error.InvalidTree;
                    const ne = new_cur orelse return error.InvalidTree;
                    if (oe.is_tree) {
                        if (!std.mem.eql(u8, &oe.oid, &ne.oid)) {
                            const child_path = try formatChildPath(&path_buf, frame.prefix, oe.name);
                            if (pathspecs.mayMatchPrefix(child_path)) {
                                if (frame.depth >= max_tree_depth) return error.PathTooDeep;
                                try pushTreeFrame(repo.allocator, &stack, child_path, oe.oid, ne.oid, frame.depth + 1);
                            }
                        }
                    } else if (oe.mode != ne.mode or !std.mem.eql(u8, &oe.oid, &ne.oid)) {
                        const child_path = try formatChildPath(&path_buf, frame.prefix, oe.name);
                        if (try pathspecs.matches(child_path)) {
                            if (changes_out) |out| {
                                try appendTreeChange(repo.allocator, out, child_path, oe.mode, ne.mode, oe.oid, ne.oid);
                            } else {
                                return true;
                            }
                        }
                    }
                    const inner_skip = skipIdenticalTreePrefix(old_bytes[old_pos..], new_bytes[new_pos..]);
                    old_pos += inner_skip;
                    new_pos += inner_skip;
                    old_cur = try nextTreeEntry(old_bytes, &old_pos);
                    new_cur = try nextTreeEntry(new_bytes, &new_pos);
                },
                .old_only => {
                    const oe = old_cur orelse return error.InvalidTree;
                    const child_path = try formatChildPath(&path_buf, frame.prefix, oe.name);
                    if (oe.is_tree) {
                        if (pathspecs.mayMatchPrefix(child_path)) {
                            if (frame.depth >= max_tree_depth) return error.PathTooDeep;
                            try pushTreeFrame(repo.allocator, &stack, child_path, oe.oid, null, frame.depth + 1);
                        }
                    } else if (try pathspecs.matches(child_path)) {
                        if (changes_out) |out| {
                            try appendTreeChange(repo.allocator, out, child_path, oe.mode, null, oe.oid, zero_oid);
                        } else {
                            return true;
                        }
                    }
                    old_cur = try nextTreeEntry(old_bytes, &old_pos);
                },
                .new_only => {
                    const ne = new_cur orelse return error.InvalidTree;
                    const child_path = try formatChildPath(&path_buf, frame.prefix, ne.name);
                    if (ne.is_tree) {
                        if (pathspecs.mayMatchPrefix(child_path)) {
                            if (frame.depth >= max_tree_depth) return error.PathTooDeep;
                            try pushTreeFrame(repo.allocator, &stack, child_path, null, ne.oid, frame.depth + 1);
                        }
                    } else if (try pathspecs.matches(child_path)) {
                        if (changes_out) |out| {
                            try appendTreeChange(repo.allocator, out, child_path, null, ne.mode, zero_oid, ne.oid);
                        } else {
                            return true;
                        }
                    }
                    new_cur = try nextTreeEntry(new_bytes, &new_pos);
                },
            }
        }
    }

    return if (changes_out) |out| out.items.len > 0 else false;
}

/// Diffs two Git tree objects iteratively with subtree-OID pruning and pathspec filtering.
/// Returns changes sorted by path ascending. Caller releases the result via `freeTreeChanges`.
pub fn diffTreeObjectsCached(
    repo: Repo,
    old_tree_oid: ?objects.Oid,
    new_tree_oid: ?objects.Oid,
    pathspecs: *const Pathspecs,
    tree_cache: ?*TreeByteCache,
) ![]TreeChange {
    var changes: std.ArrayList(TreeChange) = .empty;
    errdefer {
        for (changes.items) |ch| repo.allocator.free(ch.path);
        changes.deinit(repo.allocator);
    }
    _ = try diffTreeObjectsImpl(repo, old_tree_oid, new_tree_oid, pathspecs, &changes, tree_cache);
    std.mem.sort(TreeChange, changes.items, {}, treeChangeLess);
    return changes.toOwnedSlice(repo.allocator);
}

/// Diffs two Git tree objects iteratively with subtree-OID pruning and pathspec filtering.
/// Returns changes sorted by path ascending. Caller releases the result via `freeTreeChanges`.
pub fn diffTreeObjects(
    repo: Repo,
    old_tree_oid: ?objects.Oid,
    new_tree_oid: ?objects.Oid,
    pathspecs: *const Pathspecs,
) ![]TreeChange {
    return diffTreeObjectsCached(repo, old_tree_oid, new_tree_oid, pathspecs, null);
}

fn collectTreeChanges(
    allocator: std.mem.Allocator,
    old_entries: []const worktree.Entry,
    new_entries: []const worktree.Entry,
    pathspecs: *const Pathspecs,
) ![]TreeChange {
    var changes: std.ArrayList(TreeChange) = .empty;
    errdefer changes.deinit(allocator);

    var i: usize = 0;
    var j: usize = 0;
    while (i < old_entries.len or j < new_entries.len) {
        if (i < old_entries.len and j < new_entries.len) {
            const ord = std.mem.order(u8, old_entries[i].path, new_entries[j].path);
            switch (ord) {
                .eq => {
                    const o = old_entries[i];
                    const n = new_entries[j];
                    if ((o.mode != n.mode or !std.mem.eql(u8, &o.oid, &n.oid)) and try pathspecs.matches(o.path)) {
                        try changes.append(allocator, .{
                            .path = o.path,
                            .old_mode = o.mode,
                            .new_mode = n.mode,
                            .old_oid = o.oid,
                            .new_oid = n.oid,
                        });
                    }
                    const path = o.path;
                    while (i < old_entries.len and std.mem.eql(u8, old_entries[i].path, path)) i += 1;
                    while (j < new_entries.len and std.mem.eql(u8, new_entries[j].path, path)) j += 1;
                },
                .lt => {
                    const o = old_entries[i];
                    if (try pathspecs.matches(o.path)) {
                        try changes.append(allocator, .{
                            .path = o.path,
                            .old_mode = o.mode,
                            .new_mode = null,
                            .old_oid = o.oid,
                            .new_oid = zero_oid,
                        });
                    }
                    const path = o.path;
                    while (i < old_entries.len and std.mem.eql(u8, old_entries[i].path, path)) i += 1;
                },
                .gt => {
                    const n = new_entries[j];
                    if (try pathspecs.matches(n.path)) {
                        try changes.append(allocator, .{
                            .path = n.path,
                            .old_mode = null,
                            .new_mode = n.mode,
                            .old_oid = zero_oid,
                            .new_oid = n.oid,
                        });
                    }
                    const path = n.path;
                    while (j < new_entries.len and std.mem.eql(u8, new_entries[j].path, path)) j += 1;
                },
            }
        } else if (i < old_entries.len) {
            const o = old_entries[i];
            if (try pathspecs.matches(o.path)) {
                try changes.append(allocator, .{
                    .path = o.path,
                    .old_mode = o.mode,
                    .new_mode = null,
                    .old_oid = o.oid,
                    .new_oid = zero_oid,
                });
            }
            const path = o.path;
            while (i < old_entries.len and std.mem.eql(u8, old_entries[i].path, path)) i += 1;
        } else {
            const n = new_entries[j];
            if (try pathspecs.matches(n.path)) {
                try changes.append(allocator, .{
                    .path = n.path,
                    .old_mode = null,
                    .new_mode = n.mode,
                    .old_oid = zero_oid,
                    .new_oid = n.oid,
                });
            }
            const path = n.path;
            while (j < new_entries.len and std.mem.eql(u8, new_entries[j].path, path)) j += 1;
        }
    }
    return changes.toOwnedSlice(allocator);
}

pub const DiffMode = enum {
    patch,
    stat,
    shortstat,
    name_only,
    name_status,
    numstat,
    raw,
};

pub const DiffOptions = struct {
    cached: bool = false,
    mode: DiffMode = .patch,
    quote_path: bool = true,
    quiet: bool = false,
    nul_terminated: bool = false,
    no_abbrev: bool = false,
    ignore_all_space: bool = false,
    filter_renames_only: bool = false,
    detect_renames: bool = false,
};

fn changeStatusChar(old_mode: ?u32, new_mode: ?u32) u8 {
    const om = old_mode orelse return 'A';
    const nm = new_mode orelse return 'D';
    if ((om & 0o170000) != (nm & 0o170000)) return 'T';
    return 'M';
}

fn ensureEntriesSorted(entries: []worktree.Entry) void {
    if (entries.len < 2) return;
    for (1..entries.len) |i| {
        if (std.mem.order(u8, entries[i - 1].path, entries[i].path) == .gt) {
            std.mem.sort(worktree.Entry, entries, {}, struct {
                fn less(_: void, a: worktree.Entry, b: worktree.Entry) bool {
                    return std.mem.order(u8, a.path, b.path) == .lt;
                }
            }.less);
            return;
        }
    }
}

fn appendFileStat(
    allocator: std.mem.Allocator,
    stats: *std.ArrayList(FileStatEntry),
    path: []const u8,
    quote_path: bool,
    need_display_path: bool,
    same_oid: bool,
    old_data: []const u8,
    new_data: []const u8,
    max_path_width: *usize,
    max_changes: *usize,
    total_ins: *usize,
    total_del: *usize,
) !void {
    const display_path: []u8 = if (need_display_path) blk: {
        var path_out: std.Io.Writer.Allocating = .init(allocator);
        errdefer path_out.deinit();
        try writePath(&path_out.writer, path, quote_path);
        const owned = try path_out.toOwnedSlice();
        if (owned.len > max_path_width.*) max_path_width.* = owned.len;
        break :blk owned;
    } else try allocator.alloc(u8, 0);
    errdefer allocator.free(display_path);

    const binary = !same_oid and (isBinary(old_data) or isBinary(new_data));
    var ins: usize = 0;
    var del: usize = 0;
    if (!same_oid and !binary) {
        const trimmed = trimCommonBytes(old_data, new_data, 0);
        const old_lines = try splitLines(allocator, trimmed.old_slice);
        defer allocator.free(old_lines);
        const new_lines = try splitLines(allocator, trimmed.new_slice);
        defer allocator.free(new_lines);
        var ld = try diffLines(allocator, old_lines, new_lines);
        defer ld.deinit(allocator);
        ins = ld.insertions;
        del = ld.deletions;
    }
    total_ins.* = try std.math.add(usize, total_ins.*, ins);
    total_del.* = try std.math.add(usize, total_del.*, del);
    const ch_total = try std.math.add(usize, ins, del);
    if (ch_total > max_changes.*) max_changes.* = ch_total;

    try stats.append(allocator, .{
        .display_path = display_path,
        .is_binary = binary,
        .old_bytes = old_data.len,
        .new_bytes = new_data.len,
        .insertions = ins,
        .deletions = del,
    });
}

fn stripAllSpaceAlloc(allocator: std.mem.Allocator, data: []const u8) ![]u8 {
    var out = try allocator.alloc(u8, data.len);
    errdefer allocator.free(out);
    var len: usize = 0;
    for (data) |b| {
        if (b == ' ' or b == '\t' or b == '\r') continue;
        out[len] = b;
        len += 1;
    }
    return allocator.realloc(out, len);
}

fn writeRawEntry(
    old_mode: ?u32,
    new_mode: ?u32,
    old_oid: objects.Oid,
    new_oid: objects.Oid,
    path: []const u8,
    opts: DiffOptions,
    writer: *std.Io.Writer,
) !void {
    const om: u32 = old_mode orelse 0;
    const nm: u32 = new_mode orelse 0;
    const old_hex = objects.formatOid(if (old_mode != null) old_oid else zero_oid);
    const new_hex = objects.formatOid(if (new_mode != null) new_oid else zero_oid);
    const oid_len: usize = if (opts.no_abbrev) 40 else 7;
    const status_ch = changeStatusChar(old_mode, new_mode);
    try writer.print(":{o:0>6} {o:0>6} {s} {s} {c}", .{
        om,
        nm,
        old_hex[0..oid_len],
        new_hex[0..oid_len],
        status_ch,
    });
    if (opts.nul_terminated) {
        try writer.writeByte(0);
        try writer.writeAll(path);
        try writer.writeByte(0);
    } else {
        try writer.writeByte('\t');
        try writePath(writer, path, opts.quote_path);
        try writer.writeByte('\n');
    }
}

fn writeNumstatEntry(
    allocator: std.mem.Allocator,
    path: []const u8,
    same_oid: bool,
    old_data: []const u8,
    new_data: []const u8,
    opts: DiffOptions,
    writer: *std.Io.Writer,
) !void {
    const binary = !same_oid and (isBinary(old_data) or isBinary(new_data));
    if (binary) {
        try writer.writeAll("-\t-\t");
    } else if (same_oid) {
        try writer.writeAll("0\t0\t");
    } else {
        var ins: usize = 0;
        var del: usize = 0;
        if (opts.ignore_all_space) {
            const old_clean = try stripAllSpaceAlloc(allocator, old_data);
            defer allocator.free(old_clean);
            const new_clean = try stripAllSpaceAlloc(allocator, new_data);
            defer allocator.free(new_clean);
            if (std.mem.eql(u8, old_clean, new_clean)) {
                try writer.writeAll("0\t0\t");
            } else {
                const trimmed = trimCommonBytes(old_clean, new_clean, 0);
                const old_lines = try splitLines(allocator, trimmed.old_slice);
                defer allocator.free(old_lines);
                const new_lines = try splitLines(allocator, trimmed.new_slice);
                defer allocator.free(new_lines);
                var ld = try diffLines(allocator, old_lines, new_lines);
                defer ld.deinit(allocator);
                ins = ld.insertions;
                del = ld.deletions;
                try writer.print("{d}\t{d}\t", .{ ins, del });
            }
        } else {
            const trimmed = trimCommonBytes(old_data, new_data, 0);
            const old_lines = try splitLines(allocator, trimmed.old_slice);
            defer allocator.free(old_lines);
            const new_lines = try splitLines(allocator, trimmed.new_slice);
            defer allocator.free(new_lines);
            var ld = try diffLines(allocator, old_lines, new_lines);
            defer ld.deinit(allocator);
            ins = ld.insertions;
            del = ld.deletions;
            try writer.print("{d}\t{d}\t", .{ ins, del });
        }
    }
    if (opts.nul_terminated) {
        try writer.writeAll(path);
        try writer.writeByte(0);
    } else {
        try writePath(writer, path, opts.quote_path);
        try writer.writeByte('\n');
    }
}

fn diffEntriesAgainstWorktree(
    repo: Repo,
    entries: []const worktree.Entry,
    index_mtime_ns: ?i96,
    pathspecs: *const Pathspecs,
    opts: DiffOptions,
    writer: *std.Io.Writer,
) !bool {
    if (opts.filter_renames_only) return false;
    var dir_cache = worktree.DirCache.init(repo);
    defer dir_cache.deinit();

    var stats: std.ArrayList(FileStatEntry) = .empty;
    defer {
        for (stats.items) |entry| repo.allocator.free(entry.display_path);
        stats.deinit(repo.allocator);
    }
    var max_path_width: usize = 0;
    var max_changes: usize = 0;
    var total_ins: usize = 0;
    var total_del: usize = 0;
    var has_changes = false;

    const pre_status: []u8 = if (entries.len >= 4096 and !opts.quiet)
        try repo.allocator.alloc(u8, entries.len)
    else
        &.{};
    defer if (pre_status.len > 0) repo.allocator.free(pre_status);
    if (pre_status.len > 0) {
        const Scanner = worktree.TrackedScanner(Pathspecs);
        @memset(pre_status, ' ');
        const mid = entries.len / 2;
        var bg = repo.io.async(Scanner.scanRange, .{ repo, entries[mid..], pre_status[mid..], index_mtime_ns, pathspecs });
        const main_res = Scanner.scanRange(repo, entries[0..mid], pre_status[0..mid], index_mtime_ns, pathspecs);
        const bg_res = bg.await(repo.io);
        try main_res;
        try bg_res;
    }

    for (entries, 0..) |entry, ei| {
        if (pre_status.len > 0) {
            if (pre_status[ei] == ' ') continue;
        } else if (!try pathspecs.matches(entry.path)) {
            continue;
        }
        const inspected = try worktree.inspectEntry(repo, &dir_cache, entry, index_mtime_ns);
        const new_mode: ?u32 = inspected.mode;
        const new_oid: objects.Oid = if (new_mode != null)
            (inspected.oid orelse continue)
        else
            zero_oid;
        if (new_mode) |actual_mode| {
            if (actual_mode == entry.mode and std.mem.eql(u8, &new_oid, &entry.oid)) continue;
        }
        has_changes = true;
        if (opts.quiet) return true;

        switch (opts.mode) {
            .name_only => {
                if (opts.nul_terminated) {
                    try writer.writeAll(entry.path);
                    try writer.writeByte(0);
                } else {
                    try writePath(writer, entry.path, opts.quote_path);
                    try writer.writeByte('\n');
                }
                continue;
            },
            .name_status => {
                try writer.writeByte(changeStatusChar(entry.mode, new_mode));
                if (opts.nul_terminated) {
                    try writer.writeByte(0);
                    try writer.writeAll(entry.path);
                    try writer.writeByte(0);
                } else {
                    try writer.writeByte('\t');
                    try writePath(writer, entry.path, opts.quote_path);
                    try writer.writeByte('\n');
                }
                continue;
            },
            .raw => {
                try writeRawEntry(entry.mode, new_mode, entry.oid, new_oid, entry.path, opts, writer);
                continue;
            },
            .patch, .stat, .shortstat, .numstat => {},
        }

        const same_oid = new_mode != null and std.mem.eql(u8, &new_oid, &entry.oid);
        const old_data = if (same_oid)
            try repo.allocator.alloc(u8, 0)
        else
            try loadTreeEntryBytes(repo, entry.mode, entry.oid);
        defer repo.allocator.free(old_data);

        const new_data = if (new_mode) |actual_mode|
            if (same_oid)
                try repo.allocator.alloc(u8, 0)
            else if (actual_mode == 0o160000)
                try loadTreeEntryBytes(repo, actual_mode, new_oid)
            else
                try readWorktreeBytes(repo, &dir_cache, entry.path, actual_mode)
        else
            try repo.allocator.alloc(u8, 0);
        defer repo.allocator.free(new_data);

        if (opts.mode == .numstat) {
            try writeNumstatEntry(repo.allocator, entry.path, same_oid, old_data, new_data, opts, writer);
        } else if (opts.mode == .stat or opts.mode == .shortstat) {
            try appendFileStat(
                repo.allocator,
                &stats,
                entry.path,
                opts.quote_path,
                opts.mode != .shortstat,
                same_oid,
                old_data,
                new_data,
                &max_path_width,
                &max_changes,
                &total_ins,
                &total_del,
            );
        } else {
            try writeFileDiff(repo.allocator, .{
                .path = entry.path,
                .old_mode = entry.mode,
                .new_mode = new_mode,
                .old_oid = entry.oid,
                .new_oid = new_oid,
                .old_data = old_data,
                .new_data = new_data,
            }, opts.quote_path, writer);
        }
    }

    if (stats.items.len > 0) {
        if (opts.mode == .stat) {
            try writeDiffStatEntries(stats.items, max_path_width, max_changes, total_ins, total_del, "", writer);
        } else if (opts.mode == .shortstat) {
            try writeShortStatSummary(stats.items.len, total_ins, total_del, writer);
        }
    }
    return has_changes;
}

/// Loads the new side of `change`: the worktree file when `dir_cache` is given, otherwise the blob.
fn loadNewSide(repo: Repo, dir_cache: ?*worktree.DirCache, change: TreeChange) ![]u8 {
    const m = change.new_mode orelse return repo.allocator.alloc(u8, 0);
    if (m == 0o160000) return loadTreeEntryBytes(repo, m, change.new_oid);
    if (dir_cache) |dc| {
        if (!change.from_index) return readWorktreeBytes(repo, dc, change.path, m);
    }
    return loadBlobBytes(repo, change.new_oid);
}

fn similarityScore(allocator: std.mem.Allocator, a: []const u8, b: []const u8) !u8 {
    if (a.len == 0 or b.len == 0) return 0;
    if (std.mem.eql(u8, a, b)) return 100;
    const min_len = @min(a.len, b.len);
    const max_len = @max(a.len, b.len);
    // Quick length ratio rejection: cannot reach 50% if smaller < half of larger.
    if (min_len * 2 < max_len) return 0;
    if (isBinary(a) or isBinary(b)) return 0;

    var counts: std.AutoHashMapUnmanaged(u64, u32) = .empty;
    defer counts.deinit(allocator);
    var it_a = std.mem.splitScalar(u8, a, '\n');
    var lines_a: usize = 0;
    while (it_a.next()) |line| {
        lines_a += 1;
        if (lines_a > 20000) break;
        if (line.len == 0) continue;
        const h = std.hash.Wyhash.hash(0, line);
        const gop = try counts.getOrPut(allocator, h);
        if (gop.found_existing) {
            gop.value_ptr.* +|= 1;
        } else {
            gop.value_ptr.* = 1;
        }
    }
    var matched_bytes: usize = 0;
    var it_b = std.mem.splitScalar(u8, b, '\n');
    var lines_b: usize = 0;
    while (it_b.next()) |line| {
        lines_b += 1;
        if (lines_b > 20000) break;
        if (line.len == 0) continue;
        const h = std.hash.Wyhash.hash(0, line);
        if (counts.getPtr(h)) |ptr| {
            if (ptr.* > 0) {
                ptr.* -= 1;
                matched_bytes += line.len + 1;
            }
        }
    }
    const pct: u64 = (@as(u64, @min(matched_bytes, max_len)) * 100) / @as(u64, max_len);
    return @intCast(@min(pct, 99));
}

/// Detects exact and similarity (>=50%) renames between deleted and added entries.
/// Caller frees the returned slice (paths remain borrowed from `changes`).
pub fn detectRenames(
    repo: Repo,
    changes: []const TreeChange,
    dir_cache: ?*worktree.DirCache,
) ![]TreeChange {
    var deleted_idx: std.ArrayList(usize) = .empty;
    defer deleted_idx.deinit(repo.allocator);
    var added_idx: std.ArrayList(usize) = .empty;
    defer added_idx.deinit(repo.allocator);
    for (changes, 0..) |ch, i| {
        if (ch.old_mode != null and ch.new_mode == null) {
            try deleted_idx.append(repo.allocator, i);
        } else if (ch.old_mode == null and ch.new_mode != null) {
            try added_idx.append(repo.allocator, i);
        }
    }
    if (deleted_idx.items.len == 0 or added_idx.items.len == 0) {
        return repo.allocator.dupe(TreeChange, changes);
    }

    const used_del = try repo.allocator.alloc(bool, deleted_idx.items.len);
    defer repo.allocator.free(used_del);
    @memset(used_del, false);
    const used_add = try repo.allocator.alloc(bool, added_idx.items.len);
    defer repo.allocator.free(used_add);
    @memset(used_add, false);

    var out: std.ArrayList(TreeChange) = .empty;
    errdefer out.deinit(repo.allocator);

    // Pass 1: O(D + A) exact OID matches (score 100) via hash map.
    var add_by_oid: std.AutoHashMapUnmanaged(objects.Oid, usize) = .empty;
    defer add_by_oid.deinit(repo.allocator);
    const add_next = try repo.allocator.alloc(?usize, added_idx.items.len);
    defer repo.allocator.free(add_next);
    @memset(add_next, null);
    var a_rev: usize = added_idx.items.len;
    while (a_rev > 0) {
        a_rev -= 1;
        const oid = changes[added_idx.items[a_rev]].new_oid;
        const gop = try add_by_oid.getOrPut(repo.allocator, oid);
        if (gop.found_existing) {
            add_next[a_rev] = gop.value_ptr.*;
        }
        gop.value_ptr.* = a_rev;
    }
    for (deleted_idx.items, 0..) |di, d_pos| {
        const dch = changes[di];
        if (add_by_oid.getPtr(dch.old_oid)) |head_ptr| {
            var cur_opt: ?usize = head_ptr.*;
            while (cur_opt) |a_pos| {
                cur_opt = add_next[a_pos];
                if (!used_add[a_pos]) {
                    head_ptr.* = cur_opt orelse a_pos;
                    const ach = changes[added_idx.items[a_pos]];
                    used_del[d_pos] = true;
                    used_add[a_pos] = true;
                    try out.append(repo.allocator, .{
                        .path = ach.path,
                        .old_path = dch.path,
                        .rename_score = 100,
                        .old_mode = dch.old_mode,
                        .new_mode = ach.new_mode,
                        .old_oid = dch.old_oid,
                        .new_oid = ach.new_oid,
                        .from_index = ach.from_index,
                    });
                    break;
                }
            }
        }
    }

    // Pass 2: similarity matching (>=50%) for bounded remaining pairs (overflow-safe on 32-bit).
    var rem_d: usize = 0;
    for (used_del) |u| {
        if (!u) rem_d += 1;
    }
    var rem_a: usize = 0;
    for (used_add) |u| {
        if (!u) rem_a += 1;
    }
    if (rem_d > 0 and rem_a > 0 and rem_d <= 4096 and rem_a <= 4096 and rem_d * rem_a <= 4096) {
        for (deleted_idx.items, 0..) |di, d_pos| {
            if (used_del[d_pos]) continue;
            const dch = changes[di];
            const d_bytes = try loadTreeEntryBytes(repo, dch.old_mode, dch.old_oid);
            defer repo.allocator.free(d_bytes);
            var best_score: u8 = 49;
            var best_a_pos: ?usize = null;
            for (added_idx.items, 0..) |ai, a_pos| {
                if (used_add[a_pos]) continue;
                const ach = changes[ai];
                const a_bytes = loadNewSide(repo, dir_cache, ach) catch |err| switch (err) {
                    error.FileNotFound => continue,
                    else => return err,
                };
                defer repo.allocator.free(a_bytes);
                const sc = try similarityScore(repo.allocator, d_bytes, a_bytes);
                if (sc > best_score) {
                    best_score = sc;
                    best_a_pos = a_pos;
                }
            }
            if (best_a_pos) |a_pos| {
                const ach = changes[added_idx.items[a_pos]];
                used_del[d_pos] = true;
                used_add[a_pos] = true;
                try out.append(repo.allocator, .{
                    .path = ach.path,
                    .old_path = dch.path,
                    .rename_score = best_score,
                    .old_mode = dch.old_mode,
                    .new_mode = ach.new_mode,
                    .old_oid = dch.old_oid,
                    .new_oid = ach.new_oid,
                    .from_index = ach.from_index,
                });
            }
        }
    }

    // Emit all non-D/A entries and unpaired D/A entries.
    for (changes) |ch| {
        if (ch.old_mode != null and ch.new_mode != null) {
            try out.append(repo.allocator, ch);
        }
    }
    for (deleted_idx.items, 0..) |di, d_pos| {
        if (!used_del[d_pos]) try out.append(repo.allocator, changes[di]);
    }
    for (added_idx.items, 0..) |ai, a_pos| {
        if (!used_add[a_pos]) try out.append(repo.allocator, changes[ai]);
    }

    std.mem.sort(TreeChange, out.items, {}, treeChangeLess);
    return out.toOwnedSlice(repo.allocator);
}

fn writeRawRenameEntry(ch: TreeChange, opts: DiffOptions, writer: *std.Io.Writer) !void {
    const old_mode = ch.old_mode orelse 0;
    const new_mode = ch.new_mode orelse 0;
    const old_hex = objects.formatOid(ch.old_oid);
    const new_hex = objects.formatOid(ch.new_oid);
    const oid_len: usize = if (opts.no_abbrev) 40 else 7;
    const src_path = ch.old_path orelse ch.path;
    try writer.print(":{o:0>6} {o:0>6} {s} {s} R{d:0>3}", .{
        old_mode,
        new_mode,
        old_hex[0..oid_len],
        new_hex[0..oid_len],
        ch.rename_score,
    });
    if (opts.nul_terminated) {
        try writer.writeByte(0);
        try writer.writeAll(src_path);
        try writer.writeByte(0);
        try writer.writeAll(ch.path);
        try writer.writeByte(0);
    } else {
        try writer.writeByte('\t');
        try writePath(writer, src_path, opts.quote_path);
        try writer.writeByte('\t');
        try writePath(writer, ch.path, opts.quote_path);
        try writer.writeByte('\n');
    }
}

fn makeWorkerRepo(repo: Repo, worker_packs: *pack.Cache) Repo {
    worker_packs.pack_subpath = repo.packs.pack_subpath;
    return .{
        .allocator = repo.allocator,
        .io = repo.io,
        .dir = repo.dir,
        .git = repo.git,
        .common = repo.common,
        .packs = worker_packs,
        .cg = null,
        .shallow = repo.shallow,
        .index_file = repo.index_file,
        .is_bare = repo.is_bare,
        .objects_dir = repo.objects_dir,
        .alt_objects = repo.alt_objects,
    };
}

fn emitPatchRange(
    repo: Repo,
    changes: []const TreeChange,
    dir_cache: ?*worktree.DirCache,
    opts: DiffOptions,
    writer: *std.Io.Writer,
) !bool {
    var emitted_any = false;
    for (changes) |ch| {
        if (opts.filter_renames_only and ch.rename_score == 0) continue;
        const same_oid = std.mem.eql(u8, &ch.old_oid, &ch.new_oid);
        const old_data = if (ch.old_mode == null or same_oid)
            try repo.allocator.alloc(u8, 0)
        else
            try loadTreeEntryBytes(repo, ch.old_mode, ch.old_oid);
        defer repo.allocator.free(old_data);
        const new_data = if (ch.new_mode == null or same_oid)
            try repo.allocator.alloc(u8, 0)
        else
            try loadNewSide(repo, dir_cache, ch);
        defer repo.allocator.free(new_data);
        const st = try writeFileDiffWithStats(repo.allocator, .{
            .path = ch.path,
            .old_path = ch.old_path,
            .rename_score = ch.rename_score,
            .old_mode = ch.old_mode,
            .new_mode = ch.new_mode,
            .old_oid = ch.old_oid,
            .new_oid = ch.new_oid,
            .old_data = old_data,
            .new_data = new_data,
            .ignore_all_space = opts.ignore_all_space,
        }, opts.quote_path, writer);
        if (st.emitted) emitted_any = true;
    }
    return emitted_any;
}

fn emitPatchRangeBg(
    repo: Repo,
    changes: []const TreeChange,
    opts: DiffOptions,
    bg_out: *std.Io.Writer.Allocating,
) !bool {
    var worker_packs: pack.Cache = .init;
    defer worker_packs.deinit(repo.allocator, repo.io);
    const worker_repo = makeWorkerRepo(repo, &worker_packs);
    return emitPatchRange(worker_repo, changes, null, opts, &bg_out.writer);
}

const StatBatch = struct {
    stats: std.ArrayList(FileStatEntry) = .empty,
    max_path_width: usize = 0,
    max_changes: usize = 0,
    total_ins: usize = 0,
    total_del: usize = 0,
    emitted_any: bool = false,

    fn deinit(self: *StatBatch, allocator: std.mem.Allocator) void {
        for (self.stats.items) |entry| allocator.free(entry.display_path);
        self.stats.deinit(allocator);
    }
};

fn collectStatRange(
    repo: Repo,
    changes: []const TreeChange,
    dir_cache: ?*worktree.DirCache,
    opts: DiffOptions,
    batch: *StatBatch,
) !void {
    for (changes) |ch| {
        if (opts.filter_renames_only and ch.rename_score == 0) continue;
        const same_oid = std.mem.eql(u8, &ch.old_oid, &ch.new_oid);
        const old_data = if (ch.old_mode == null or same_oid)
            try repo.allocator.alloc(u8, 0)
        else
            try loadTreeEntryBytes(repo, ch.old_mode, ch.old_oid);
        defer repo.allocator.free(old_data);
        const new_data = if (ch.new_mode == null or same_oid)
            try repo.allocator.alloc(u8, 0)
        else
            try loadNewSide(repo, dir_cache, ch);
        defer repo.allocator.free(new_data);
        if (opts.ignore_all_space and ch.rename_score == 0 and ch.old_mode == ch.new_mode and !same_oid and !isBinary(old_data) and !isBinary(new_data)) {
            const oc = try stripAllSpaceAlloc(repo.allocator, old_data);
            defer repo.allocator.free(oc);
            const nc = try stripAllSpaceAlloc(repo.allocator, new_data);
            defer repo.allocator.free(nc);
            if (std.mem.eql(u8, oc, nc)) continue;
        }
        try appendFileStat(repo.allocator, &batch.stats, ch.path, opts.quote_path, opts.mode == .stat, same_oid, old_data, new_data, &batch.max_path_width, &batch.max_changes, &batch.total_ins, &batch.total_del);
        batch.emitted_any = true;
    }
}

fn collectStatRangeBg(
    repo: Repo,
    changes: []const TreeChange,
    opts: DiffOptions,
    batch: *StatBatch,
) !void {
    var worker_packs: pack.Cache = .init;
    defer worker_packs.deinit(repo.allocator, repo.io);
    const worker_repo = makeWorkerRepo(repo, &worker_packs);
    try collectStatRange(worker_repo, changes, null, opts, batch);
}

fn emitTreeChangesWithWorktree(
    repo: Repo,
    raw_changes: []const TreeChange,
    dir_cache: ?*worktree.DirCache,
    opts: DiffOptions,
    writer: *std.Io.Writer,
) !bool {
    const owned_renamed: ?[]TreeChange = if (opts.detect_renames or opts.filter_renames_only)
        try detectRenames(repo, raw_changes, dir_cache)
    else
        null;
    defer if (owned_renamed) |s| repo.allocator.free(s);
    const changes: []const TreeChange = owned_renamed orelse raw_changes;

    var emitted_any = false;
    if (opts.quiet) {
        for (changes) |ch| {
            if (opts.filter_renames_only and ch.rename_score == 0) continue;
            return true;
        }
        return false;
    }

    switch (opts.mode) {
        .patch => {
            if (dir_cache == null and changes.len >= 2) {
                const mid = changes.len / 2;
                var bg_out: std.Io.Writer.Allocating = .init(repo.allocator);
                defer bg_out.deinit();
                var bg = repo.io.async(emitPatchRangeBg, .{ repo, changes[mid..], opts, &bg_out });
                const main_res = emitPatchRange(repo, changes[0..mid], null, opts, writer);
                const bg_res = bg.await(repo.io);
                const main_emitted = try main_res;
                const bg_emitted = try bg_res;
                try writer.writeAll(bg_out.written());
                emitted_any = main_emitted or bg_emitted;
            } else {
                emitted_any = try emitPatchRange(repo, changes, dir_cache, opts, writer);
            }
        },
        .stat, .shortstat => {
            var main_batch: StatBatch = .{};
            defer main_batch.deinit(repo.allocator);
            if (dir_cache == null and changes.len >= 2) {
                const mid = changes.len / 2;
                var bg_batch: StatBatch = .{};
                defer bg_batch.deinit(repo.allocator);
                var bg = repo.io.async(collectStatRangeBg, .{ repo, changes[mid..], opts, &bg_batch });
                const main_res = collectStatRange(repo, changes[0..mid], null, opts, &main_batch);
                const bg_res = bg.await(repo.io);
                try main_res;
                try bg_res;
                try main_batch.stats.appendSlice(repo.allocator, bg_batch.stats.items);
                bg_batch.stats.clearRetainingCapacity();
                if (bg_batch.max_path_width > main_batch.max_path_width) main_batch.max_path_width = bg_batch.max_path_width;
                if (bg_batch.max_changes > main_batch.max_changes) main_batch.max_changes = bg_batch.max_changes;
                main_batch.total_ins = try std.math.add(usize, main_batch.total_ins, bg_batch.total_ins);
                main_batch.total_del = try std.math.add(usize, main_batch.total_del, bg_batch.total_del);
                emitted_any = main_batch.emitted_any or bg_batch.emitted_any;
            } else {
                try collectStatRange(repo, changes, dir_cache, opts, &main_batch);
                emitted_any = main_batch.emitted_any;
            }
            if (main_batch.stats.items.len > 0) {
                if (opts.mode == .stat) {
                    try writeDiffStatEntries(main_batch.stats.items, main_batch.max_path_width, main_batch.max_changes, main_batch.total_ins, main_batch.total_del, "", writer);
                } else {
                    try writeShortStatSummary(main_batch.stats.items.len, main_batch.total_ins, main_batch.total_del, writer);
                }
            }
        },
        .name_only => {
            for (changes) |ch| {
                if (opts.filter_renames_only and ch.rename_score == 0) continue;
                if (opts.ignore_all_space and ch.rename_score == 0 and ch.old_mode != null and ch.new_mode != null and ch.old_mode == ch.new_mode and !std.mem.eql(u8, &ch.old_oid, &ch.new_oid)) {
                    const od = try loadTreeEntryBytes(repo, ch.old_mode, ch.old_oid);
                    defer repo.allocator.free(od);
                    const nd = try loadNewSide(repo, dir_cache, ch);
                    defer repo.allocator.free(nd);
                    if (!isBinary(od) and !isBinary(nd)) {
                        const oc = try stripAllSpaceAlloc(repo.allocator, od);
                        defer repo.allocator.free(oc);
                        const nc = try stripAllSpaceAlloc(repo.allocator, nd);
                        defer repo.allocator.free(nc);
                        if (std.mem.eql(u8, oc, nc)) continue;
                    }
                }
                if (opts.nul_terminated) {
                    try writer.writeAll(ch.path);
                    try writer.writeByte(0);
                } else {
                    try writePath(writer, ch.path, opts.quote_path);
                    try writer.writeByte('\n');
                }
                emitted_any = true;
            }
        },
        .name_status => {
            for (changes) |ch| {
                if (opts.filter_renames_only and ch.rename_score == 0) continue;
                if (ch.rename_score > 0) {
                    if (ch.old_path) |old_p| {
                        try writer.print("R{d:0>3}", .{ch.rename_score});
                        if (opts.nul_terminated) {
                            try writer.writeByte(0);
                            try writer.writeAll(old_p);
                            try writer.writeByte(0);
                            try writer.writeAll(ch.path);
                            try writer.writeByte(0);
                        } else {
                            try writer.writeByte('\t');
                            try writePath(writer, old_p, opts.quote_path);
                            try writer.writeByte('\t');
                            try writePath(writer, ch.path, opts.quote_path);
                            try writer.writeByte('\n');
                        }
                        emitted_any = true;
                        continue;
                    }
                }
                if (opts.ignore_all_space and ch.old_mode != null and ch.new_mode != null and ch.old_mode == ch.new_mode and !std.mem.eql(u8, &ch.old_oid, &ch.new_oid)) {
                    const od = try loadTreeEntryBytes(repo, ch.old_mode, ch.old_oid);
                    defer repo.allocator.free(od);
                    const nd = try loadNewSide(repo, dir_cache, ch);
                    defer repo.allocator.free(nd);
                    if (!isBinary(od) and !isBinary(nd)) {
                        const oc = try stripAllSpaceAlloc(repo.allocator, od);
                        defer repo.allocator.free(oc);
                        const nc = try stripAllSpaceAlloc(repo.allocator, nd);
                        defer repo.allocator.free(nc);
                        if (std.mem.eql(u8, oc, nc)) continue;
                    }
                }
                try writer.writeByte(changeStatusChar(ch.old_mode, ch.new_mode));
                if (opts.nul_terminated) {
                    try writer.writeByte(0);
                    try writer.writeAll(ch.path);
                    try writer.writeByte(0);
                } else {
                    try writer.writeByte('\t');
                    try writePath(writer, ch.path, opts.quote_path);
                    try writer.writeByte('\n');
                }
                emitted_any = true;
            }
        },
        .raw => {
            for (changes) |ch| {
                if (opts.filter_renames_only and ch.rename_score == 0) continue;
                if (ch.rename_score > 0 and ch.old_path != null) {
                    try writeRawRenameEntry(ch, opts, writer);
                } else {
                    try writeRawEntry(ch.old_mode, ch.new_mode, ch.old_oid, ch.new_oid, ch.path, opts, writer);
                }
                emitted_any = true;
            }
        },
        .numstat => {
            for (changes) |ch| {
                if (opts.filter_renames_only and ch.rename_score == 0) continue;
                const same_oid = std.mem.eql(u8, &ch.old_oid, &ch.new_oid);
                const old_data = if (ch.old_mode == null or same_oid)
                    try repo.allocator.alloc(u8, 0)
                else
                    try loadTreeEntryBytes(repo, ch.old_mode, ch.old_oid);
                defer repo.allocator.free(old_data);
                const new_data = if (ch.new_mode == null or same_oid)
                    try repo.allocator.alloc(u8, 0)
                else
                    try loadNewSide(repo, dir_cache, ch);
                defer repo.allocator.free(new_data);

                if (ch.rename_score > 0) {
                    if (ch.old_path) |old_p| {
                        const binary = !same_oid and (isBinary(old_data) or isBinary(new_data));
                        if (binary) {
                            try writer.writeAll("-\t-\t");
                        } else if (same_oid) {
                            try writer.writeAll("0\t0\t");
                        } else {
                            const trimmed = trimCommonBytes(old_data, new_data, 0);
                            const old_lines = try splitLines(repo.allocator, trimmed.old_slice);
                            defer repo.allocator.free(old_lines);
                            const new_lines = try splitLines(repo.allocator, trimmed.new_slice);
                            defer repo.allocator.free(new_lines);
                            var ld = try diffLines(repo.allocator, old_lines, new_lines);
                            defer ld.deinit(repo.allocator);
                            try writer.print("{d}\t{d}\t", .{ ld.insertions, ld.deletions });
                        }
                        if (opts.nul_terminated) {
                            try writer.writeByte(0);
                            try writer.writeAll(old_p);
                            try writer.writeByte(0);
                            try writer.writeAll(ch.path);
                            try writer.writeByte(0);
                        } else {
                            const new_p = ch.path;
                            var common_slash: usize = 0;
                            const min_l = @min(old_p.len, new_p.len);
                            var k: usize = 0;
                            while (k < min_l and old_p[k] == new_p[k]) : (k += 1) {
                                if (old_p[k] == '/') common_slash = k + 1;
                            }
                            if (common_slash > 0) {
                                try writePath(writer, old_p[0..common_slash], opts.quote_path);
                                try writer.writeByte('{');
                                try writePath(writer, old_p[common_slash..], opts.quote_path);
                                try writer.writeAll(" => ");
                                try writePath(writer, new_p[common_slash..], opts.quote_path);
                                try writer.writeAll("}\n");
                            } else {
                                try writePath(writer, old_p, opts.quote_path);
                                try writer.writeAll(" => ");
                                try writePath(writer, new_p, opts.quote_path);
                                try writer.writeByte('\n');
                            }
                        }
                        emitted_any = true;
                        continue;
                    }
                }

                try writeNumstatEntry(repo.allocator, ch.path, same_oid, old_data, new_data, opts, writer);
                emitted_any = true;
            }
        },
    }
    return emitted_any;
}

fn emitTreeChanges(
    repo: Repo,
    changes: []const TreeChange,
    opts: DiffOptions,
    writer: *std.Io.Writer,
) !bool {
    return emitTreeChangesWithWorktree(repo, changes, null, opts, writer);
}

fn diffRevAndIndexAgainstWorktree(
    repo: Repo,
    rev_tree: []const worktree.Entry,
    index_entries: []const worktree.Entry,
    index_mtime_ns: ?i96,
    rev_is_index: bool,
    pathspecs: *const Pathspecs,
    opts: DiffOptions,
    writer: *std.Io.Writer,
) !bool {
    var dir_cache = worktree.DirCache.init(repo);
    defer dir_cache.deinit();

    var changes: std.ArrayList(TreeChange) = .empty;
    defer changes.deinit(repo.allocator);

    var ri: usize = 0;
    var ii: usize = 0;
    while (ri < rev_tree.len or ii < index_entries.len) {
        const cmp: std.math.Order = if (ri == rev_tree.len)
            .gt
        else if (ii == index_entries.len)
            .lt
        else
            std.mem.order(u8, rev_tree[ri].path, index_entries[ii].path);

        switch (cmp) {
            .lt, .eq => {
                const entry = rev_tree[ri];
                var hidden: ?worktree.Entry = null;
                while (ri < rev_tree.len and std.mem.eql(u8, rev_tree[ri].path, entry.path)) : (ri += 1) {}
                if (cmp == .eq) {
                    // The index stands in for the file of a path that is not compared with the worktree.
                    const idx_entry = index_entries[ii];
                    if (idx_entry.ignoresWorktree()) hidden = idx_entry;
                    // Advance past any duplicate stages in index for the same path.
                    while (ii < index_entries.len and std.mem.eql(u8, index_entries[ii].path, entry.path)) : (ii += 1) {}
                }
                if (!try pathspecs.matches(entry.path)) continue;
                const inspected = try worktree.inspectEntry(repo, &dir_cache, hidden orelse entry, if (rev_is_index) index_mtime_ns else null);
                const new_mode: ?u32 = inspected.mode;
                const new_oid: objects.Oid = if (new_mode != null)
                    (inspected.oid orelse continue)
                else
                    zero_oid;
                if (new_mode) |actual_mode| {
                    if (actual_mode == entry.mode and std.mem.eql(u8, &new_oid, &entry.oid)) continue;
                }
                try changes.append(repo.allocator, .{
                    .path = entry.path,
                    .old_mode = entry.mode,
                    .new_mode = new_mode,
                    .old_oid = entry.oid,
                    .new_oid = new_oid,
                    .from_index = hidden != null,
                });
            },
            .gt => {
                // Path exists in index (staged/added) but not in rev_tree!
                const idx_entry = index_entries[ii];
                ii += 1;
                while (ii < index_entries.len and std.mem.eql(u8, index_entries[ii].path, idx_entry.path)) : (ii += 1) {}
                if (!try pathspecs.matches(idx_entry.path)) continue;
                const inspected = try worktree.inspectEntry(repo, &dir_cache, idx_entry, index_mtime_ns);
                const new_mode: ?u32 = inspected.mode;
                if (new_mode == null) continue; // deleted from worktree too -> net no-op vs rev_tree
                const new_oid = inspected.oid orelse continue;
                try changes.append(repo.allocator, .{
                    .path = idx_entry.path,
                    .old_mode = null,
                    .new_mode = new_mode,
                    .old_oid = zero_oid,
                    .new_oid = new_oid,
                    .from_index = idx_entry.ignoresWorktree(),
                });
            },
        }
    }
    return emitTreeChangesWithWorktree(repo, changes.items, &dir_cache, opts, writer);
}

/// Runs `git diff --no-index /dev/null <path>` for an untracked working-tree file.
/// Returns true iff the file exists and was emitted.
pub fn diffNoIndex(
    repo: Repo,
    file_path: []const u8,
    quote_path: bool,
    writer: *std.Io.Writer,
) !bool {
    var dir_cache = worktree.DirCache.init(repo);
    defer dir_cache.deinit();
    const p = try dir_cache.resolveParent(file_path);
    const stat = try p.dir.statFile(repo.io, p.name, .{ .follow_symlinks = false });
    const actual_mode: u32 = switch (stat.kind) {
        .sym_link => 0o120000,
        .file => if ((stat.permissions.toMode() & 0o111) != 0) 0o100755 else 0o100644,
        else => return error.InvalidPath,
    };
    const new_data = try readWorktreeBytes(repo, &dir_cache, file_path, actual_mode);
    defer repo.allocator.free(new_data);
    const new_oid = try objects.hash(.blob, new_data);
    try writeFileDiff(repo.allocator, .{
        .path = file_path,
        .old_mode = null,
        .new_mode = actual_mode,
        .old_oid = zero_oid,
        .new_oid = new_oid,
        .old_data = "",
        .new_data = new_data,
    }, quote_path, writer);
    return true;
}

/// Runs `git diff` for index-vs-worktree, `--cached`/`--staged`, `a...b`, `a..b`, or `<rev>`-vs-worktree.
/// Returns true iff at least one file differed.
pub fn runDiff(
    repo: Repo,
    rev_arg: ?[]const u8,
    pathspecs: *const Pathspecs,
    opts: DiffOptions,
    writer: *std.Io.Writer,
) !bool {
    if (opts.cached) {
        const maybe_left_oid: ?objects.Oid = if (rev_arg) |rev|
            try graph.resolveRev(repo, rev)
        else
            graph.resolveRev(repo, "HEAD") catch |err| switch (err) {
                error.UnknownRef => null,
                else => return err,
            };
        if (maybe_left_oid) |left_oid| {
            if (try worktree.indexRootTreeOid(repo)) |root_oid| {
                const left_tree_oid = try resolveCommitTreeOid(repo, left_oid);
                if (std.mem.eql(u8, &root_oid, &left_tree_oid)) return false;
            }
        }
        const idx = try worktree.indexBorrowed(repo);
        defer idx.deinit(repo.allocator);
        const left_tree = if (maybe_left_oid) |left_oid|
            try worktree.tree(repo, left_oid)
        else
            try repo.allocator.alloc(worktree.Entry, 0);
        defer worktree.free(repo, left_tree);

        ensureEntriesSorted(idx.entries);

        const changes = try collectTreeChanges(repo.allocator, left_tree, idx.entries, pathspecs);
        defer repo.allocator.free(changes);
        return emitTreeChanges(repo, changes, opts, writer);
    }

    const rev = rev_arg orelse {
        const idx = try worktree.indexBorrowed(repo);
        defer idx.deinit(repo.allocator);
        ensureEntriesSorted(idx.entries);
        if (opts.detect_renames or opts.filter_renames_only or opts.ignore_all_space) {
            return diffRevAndIndexAgainstWorktree(repo, idx.entries, &.{}, idx.mtime_ns, true, pathspecs, opts, writer);
        }
        return diffEntriesAgainstWorktree(repo, idx.entries, idx.mtime_ns, pathspecs, opts, writer);
    };

    if (std.mem.find(u8, rev, "...")) |dots| {
        const left_spec = if (dots == 0) "HEAD" else rev[0..dots];
        const right_spec = if (dots + 3 >= rev.len) "HEAD" else rev[dots + 3 ..];
        const left_oid = try graph.resolveRev(repo, left_spec);
        const right_oid = try graph.resolveRev(repo, right_spec);
        const lca = try graph.mergeBase(repo, left_oid, right_oid) orelse return error.UnknownRef;
        const left_tree_oid = try resolveCommitTreeOid(repo, lca);
        const right_tree_oid = try resolveCommitTreeOid(repo, right_oid);

        const changes = try diffTreeObjects(repo, left_tree_oid, right_tree_oid, pathspecs);
        defer freeTreeChanges(repo.allocator, changes);
        return emitTreeChanges(repo, changes, opts, writer);
    }

    if (std.mem.find(u8, rev, "..")) |dots| {
        const left_spec = if (dots == 0) "HEAD" else rev[0..dots];
        const right_spec = if (dots + 2 >= rev.len) "HEAD" else rev[dots + 2 ..];
        const left_oid = try graph.resolveRev(repo, left_spec);
        const right_oid = try graph.resolveRev(repo, right_spec);
        const left_tree_oid = try resolveCommitTreeOid(repo, left_oid);
        const right_tree_oid = try resolveCommitTreeOid(repo, right_oid);

        const changes = try diffTreeObjects(repo, left_tree_oid, right_tree_oid, pathspecs);
        defer freeTreeChanges(repo.allocator, changes);
        return emitTreeChanges(repo, changes, opts, writer);
    }

    const rev_oid = try graph.resolveRev(repo, rev);
    const rev_tree_oid = try resolveCommitTreeOid(repo, rev_oid);
    const idx_borrowed_opt = worktree.indexBorrowed(repo) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    defer if (idx_borrowed_opt) |idx| idx.deinit(repo.allocator);
    if (idx_borrowed_opt) |idx| {
        if (idx.root_tree_oid) |root_oid| {
            if (std.mem.eql(u8, &root_oid, &rev_tree_oid)) {
                ensureEntriesSorted(idx.entries);
                if (opts.detect_renames or opts.filter_renames_only or opts.ignore_all_space) {
                    return diffRevAndIndexAgainstWorktree(repo, idx.entries, &.{}, idx.mtime_ns, true, pathspecs, opts, writer);
                }
                return diffEntriesAgainstWorktree(repo, idx.entries, idx.mtime_ns, pathspecs, opts, writer);
            }
        }
    }

    const rev_tree = try worktree.tree(repo, rev_oid);
    defer worktree.free(repo, rev_tree);
    ensureEntriesSorted(rev_tree);

    if (idx_borrowed_opt) |idx| {
        ensureEntriesSorted(idx.entries);
        return diffRevAndIndexAgainstWorktree(repo, rev_tree, idx.entries, idx.mtime_ns, false, pathspecs, opts, writer);
    }
    if (opts.detect_renames or opts.filter_renames_only or opts.ignore_all_space) {
        return diffRevAndIndexAgainstWorktree(repo, rev_tree, &.{}, null, false, pathspecs, opts, writer);
    }
    return diffEntriesAgainstWorktree(repo, rev_tree, null, pathspecs, opts, writer);
}

pub const CivilDateTime = struct {
    year: i64,
    month: u8,
    day: u8,
    hour: u8,
    minute: u8,
    second: u8,
    tz: [5]u8,
};

fn parseTzOffsetSeconds(tz: []const u8) !i64 {
    if (tz.len != 5 or (tz[0] != '+' and tz[0] != '-')) return error.InvalidCommit;
    for (tz[1..5]) |c| {
        if (!std.ascii.isDigit(c)) return error.InvalidCommit;
    }
    const hours: i64 = @as(i64, tz[1] - '0') * 10 + @as(i64, tz[2] - '0');
    const mins: i64 = @as(i64, tz[3] - '0') * 10 + @as(i64, tz[4] - '0');
    if (hours > 23 or mins > 59) return error.InvalidCommit;
    const total = hours * 3600 + mins * 60;
    return if (tz[0] == '-') -total else total;
}

/// Converts Unix timestamp and Git timezone (`±HHMM`) to civil date/time using Howard Hinnant's algorithm.
pub fn unixToCivil(unix_sec: i64, tz: []const u8) !CivilDateTime {
    const offset = try parseTzOffsetSeconds(tz);
    const local_sec = try std.math.add(i64, unix_sec, offset);
    const days = try std.math.divFloor(i64, local_sec, 86400);
    const rem_i = local_sec - try std.math.mul(i64, days, 86400);
    const rem = std.math.cast(u32, rem_i) orelse return error.Overflow;

    const z = try std.math.add(i64, days, 719468);
    const era = try std.math.divFloor(i64, z, 146097);
    const doe = std.math.cast(u64, z - try std.math.mul(i64, era, 146097)) orelse return error.Overflow;
    const yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    const y_base = try std.math.add(i64, std.math.cast(i64, yoe) orelse return error.Overflow, try std.math.mul(i64, era, 400));
    const doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const mp = (5 * doy + 2) / 153;
    const day = doy - (153 * mp + 2) / 5 + 1;
    const month = if (mp < 10) mp + 3 else mp - 9;
    const year = if (month <= 2) try std.math.add(i64, y_base, 1) else y_base;

    var tz_copy: [5]u8 = undefined;
    @memcpy(&tz_copy, tz[0..5]);

    return .{
        .year = year,
        .month = std.math.cast(u8, month) orelse return error.Overflow,
        .day = std.math.cast(u8, day) orelse return error.Overflow,
        .hour = std.math.cast(u8, rem / 3600) orelse return error.Overflow,
        .minute = std.math.cast(u8, (rem % 3600) / 60) orelse return error.Overflow,
        .second = std.math.cast(u8, rem % 60) orelse return error.Overflow,
        .tz = tz_copy,
    };
}

/// Formats `unix_sec` and `tz` (`±HHMM`) as ISO-8601 strict: `YYYY-MM-DDTHH:MM:SSZ` (UTC) or `±HH:MM`.
pub fn formatIsoStrict(unix_sec: i64, tz: []const u8, buf: []u8) ![]const u8 {
    const dt = try unixToCivil(unix_sec, tz);
    if (dt.year < 0 or dt.year > 9999) return error.Overflow;
    const year_u = std.math.cast(u32, dt.year) orelse return error.Overflow;
    if (std.mem.eql(u8, dt.tz[1..5], "0000")) {
        return std.mem.print(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
            year_u,
            dt.month,
            dt.day,
            dt.hour,
            dt.minute,
            dt.second,
        });
    }
    return std.mem.print(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}{c}{s}:{s}", .{
        year_u,
        dt.month,
        dt.day,
        dt.hour,
        dt.minute,
        dt.second,
        dt.tz[0],
        dt.tz[1..3],
        dt.tz[3..5],
    });
}

/// Formats `unix_sec` and `tz` (`±HHMM`) as Git blame/show date: `YYYY-MM-DD HH:MM:SS ±HHMM`.
pub fn formatBlameDate(unix_sec: i64, tz: []const u8, buf: []u8) ![]const u8 {
    const dt = try unixToCivil(unix_sec, tz);
    if (dt.year < 0 or dt.year > 9999) return error.Overflow;
    const year_u = std.math.cast(u32, dt.year) orelse return error.Overflow;
    return std.mem.print(buf, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2} {s}", .{
        year_u,
        dt.month,
        dt.day,
        dt.hour,
        dt.minute,
        dt.second,
        &dt.tz,
    });
}

pub const ShowOptions = struct {
    stat: bool = false,
    patch: bool = true,
    pretty_tformat_short_iso: bool = false,
    format_empty: bool = false,
    name_status: bool = false,
    nul_terminated: bool = false,
    filter_renames_only: bool = false,
    detect_renames: bool = false,
    ignore_all_space: bool = false,
    quote_path: bool = true,
};

const FileStatEntry = struct {
    display_path: []u8,
    is_binary: bool,
    old_bytes: usize,
    new_bytes: usize,
    insertions: usize,
    deletions: usize,
};

fn writeShortStatSummary(
    file_count: usize,
    total_ins: usize,
    total_del: usize,
    writer: *std.Io.Writer,
) !void {
    try writer.print(" {d} {s} changed", .{
        file_count,
        if (file_count == 1) "file" else "files",
    });
    if (total_ins > 0) {
        try writer.print(", {d} {s}(+)", .{
            total_ins,
            if (total_ins == 1) "insertion" else "insertions",
        });
    }
    if (total_del > 0) {
        try writer.print(", {d} {s}(-)", .{
            total_del,
            if (total_del == 1) "deletion" else "deletions",
        });
    }
    try writer.writeByte('\n');
}

fn writeDiffStatEntries(
    stats: []const FileStatEntry,
    max_path_width: usize,
    max_changes: usize,
    total_ins: usize,
    total_del: usize,
    separator: []const u8,
    writer: *std.Io.Writer,
) !void {
    const count_width = decimalWidth(max_changes);
    try writer.writeAll(separator);
    for (stats) |st| {
        try writer.writeByte(' ');
        try writer.writeAll(st.display_path);
        const pad = max_path_width - st.display_path.len;
        for (0..pad) |_| try writer.writeByte(' ');
        try writer.writeAll(" | ");
        if (st.is_binary) {
            try writer.print("Bin {d} -> {d} bytes\n", .{ st.old_bytes, st.new_bytes });
        } else {
            const count = st.insertions + st.deletions;
            const num_w = decimalWidth(count);
            for (0..count_width - num_w) |_| try writer.writeByte(' ');
            try writer.print("{d}", .{count});
            if (count > 0) {
                try writer.writeByte(' ');
                var plus_bars: usize = st.insertions;
                var minus_bars: usize = st.deletions;
                if (max_changes != 0 and max_changes > max_stat_graph_width) {
                    const scaled_total = @max(@as(usize, 1), (count * max_stat_graph_width) / max_changes);
                    plus_bars = (st.insertions * scaled_total) / count;
                    minus_bars = scaled_total - plus_bars;
                    if (st.insertions > 0 and plus_bars == 0) {
                        plus_bars = 1;
                        if (minus_bars > 0) minus_bars -= 1;
                    }
                    if (st.deletions > 0 and minus_bars == 0) {
                        minus_bars = 1;
                        if (plus_bars > 0) plus_bars -= 1;
                    }
                }
                for (0..plus_bars) |_| try writer.writeByte('+');
                for (0..minus_bars) |_| try writer.writeByte('-');
            }
            try writer.writeByte('\n');
        }
    }

    try writeShortStatSummary(stats.len, total_ins, total_del, writer);
}

fn emitDiffStat(
    repo: Repo,
    changes: []const TreeChange,
    quote_path: bool,
    separator: []const u8,
    shortstat: bool,
    writer: *std.Io.Writer,
) !void {
    if (changes.len == 0) return;

    var stats: std.ArrayList(FileStatEntry) = .empty;
    defer {
        for (stats.items) |entry| repo.allocator.free(entry.display_path);
        stats.deinit(repo.allocator);
    }

    var max_path_width: usize = 0;
    var max_changes: usize = 0;
    var total_ins: usize = 0;
    var total_del: usize = 0;

    for (changes) |ch| {
        const same_oid = std.mem.eql(u8, &ch.old_oid, &ch.new_oid);
        const old_data = if (ch.old_mode == null or same_oid)
            try repo.allocator.alloc(u8, 0)
        else
            try loadTreeEntryBytes(repo, ch.old_mode, ch.old_oid);
        defer repo.allocator.free(old_data);

        const new_data = if (ch.new_mode == null or same_oid)
            try repo.allocator.alloc(u8, 0)
        else
            try loadTreeEntryBytes(repo, ch.new_mode, ch.new_oid);
        defer repo.allocator.free(new_data);

        try appendFileStat(
            repo.allocator,
            &stats,
            ch.path,
            quote_path,
            !shortstat,
            same_oid,
            old_data,
            new_data,
            &max_path_width,
            &max_changes,
            &total_ins,
            &total_del,
        );
    }

    if (shortstat) {
        try writeShortStatSummary(stats.items.len, total_ins, total_del, writer);
    } else {
        try writeDiffStatEntries(stats.items, max_path_width, max_changes, total_ins, total_del, separator, writer);
    }
}

fn emitDiffStatAndPatch(
    repo: Repo,
    changes: []const TreeChange,
    quote_path: bool,
    separator: []const u8,
    writer: *std.Io.Writer,
) !void {
    if (changes.len == 0) return;

    var stats: std.ArrayList(FileStatEntry) = .empty;
    defer {
        for (stats.items) |entry| repo.allocator.free(entry.display_path);
        stats.deinit(repo.allocator);
    }
    var patch_out: std.Io.Writer.Allocating = .init(repo.allocator);
    defer patch_out.deinit();

    var max_path_width: usize = 0;
    var max_changes: usize = 0;
    var total_ins: usize = 0;
    var total_del: usize = 0;

    for (changes) |ch| {
        const same_oid = std.mem.eql(u8, &ch.old_oid, &ch.new_oid);
        const old_data = if (ch.old_mode == null or same_oid)
            try repo.allocator.alloc(u8, 0)
        else
            try loadTreeEntryBytes(repo, ch.old_mode, ch.old_oid);
        defer repo.allocator.free(old_data);

        const new_data = if (ch.new_mode == null or same_oid)
            try repo.allocator.alloc(u8, 0)
        else
            try loadTreeEntryBytes(repo, ch.new_mode, ch.new_oid);
        defer repo.allocator.free(new_data);

        var path_out: std.Io.Writer.Allocating = .init(repo.allocator);
        errdefer path_out.deinit();
        try writePath(&path_out.writer, ch.path, quote_path);
        const display_path = try path_out.toOwnedSlice();
        errdefer repo.allocator.free(display_path);
        if (display_path.len > max_path_width) max_path_width = display_path.len;

        const fstats = try writeFileDiffWithStats(repo.allocator, .{
            .path = ch.path,
            .old_mode = ch.old_mode,
            .new_mode = ch.new_mode,
            .old_oid = ch.old_oid,
            .new_oid = ch.new_oid,
            .old_data = old_data,
            .new_data = new_data,
        }, quote_path, &patch_out.writer);

        total_ins = try std.math.add(usize, total_ins, fstats.insertions);
        total_del = try std.math.add(usize, total_del, fstats.deletions);
        const ch_total = try std.math.add(usize, fstats.insertions, fstats.deletions);
        if (ch_total > max_changes) max_changes = ch_total;

        try stats.append(repo.allocator, .{
            .display_path = display_path,
            .is_binary = fstats.is_binary,
            .old_bytes = old_data.len,
            .new_bytes = new_data.len,
            .insertions = fstats.insertions,
            .deletions = fstats.deletions,
        });
    }

    try writeDiffStatEntries(stats.items, max_path_width, max_changes, total_ins, total_del, separator, writer);
    try writer.writeByte('\n');
    try writer.writeAll(patch_out.written());
}

/// Runs `git show` for a commit or `<rev>:<path>` blob.
pub fn runShow(
    repo: Repo,
    rev_arg: ?[]const u8,
    pathspecs: *const Pathspecs,
    opts: ShowOptions,
    writer: *std.Io.Writer,
) !void {
    const rev = rev_arg orelse "HEAD";
    if (std.mem.findScalar(u8, rev, ':')) |colon| {
        const rev_part = if (colon == 0) "HEAD" else rev[0..colon];
        var path_part = rev[colon + 1 ..];
        if (std.mem.startsWith(u8, path_part, "./")) path_part = path_part[2..];
        const resolved = try graph.resolveRev(repo, rev_part);
        const peeled = try graph.peelObject(repo, resolved);
        defer repo.allocator.free(peeled.object.data);
        var header: graph.CommitHeader = undefined;
        try graph.parseCommitHeader(peeled.object.data, &header);
        const blob_oid = (try treeBlobAt(repo, header.tree, path_part)) orelse return error.FileNotFound;
        const blob_obj = try repo.object(blob_oid);
        defer repo.allocator.free(blob_obj.data);
        if (blob_obj.kind != .blob) return error.InvalidObject;
        try writer.writeAll(blob_obj.data);
        return;
    }
    const resolved = try graph.resolveRev(repo, rev);
    const peeled = try graph.peelObject(repo, resolved);
    defer repo.allocator.free(peeled.object.data);
    const commit = try graph.parseCommitOf(repo, peeled.oid, peeled.object.data);
    const hex = objects.formatOid(peeled.oid);

    if (opts.format_empty) {
        // Suppress commit header when --format= is specified
    } else if (opts.pretty_tformat_short_iso) {
        var date_buf: [32]u8 = undefined;
        const iso_date = try formatIsoStrict(commit.author_time, commit.author_tz, &date_buf);
        const end_subject = std.mem.findScalar(u8, commit.message, '\n') orelse commit.message.len;
        const subject = std.mem.trimEnd(u8, commit.message[0..end_subject], "\r");
        try writer.print("{s} {s} {s}\n", .{ hex[0..7], iso_date, subject });
    } else {
        var date_buf: [32]u8 = undefined;
        const formatted_date = try formatBlameDate(commit.author_time, commit.author_tz, &date_buf);
        try writer.print("commit {s}\nAuthor: {s}\nDate:   {s}\n\n", .{ &hex, commit.author, formatted_date });
        var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, commit.message, "\n"), '\n');
        while (lines.next()) |line| {
            if (line.len == 0) {
                try writer.writeByte('\n');
            } else {
                try writer.print("    {s}\n", .{line});
            }
        }
    }

    if (!opts.stat and !opts.patch and !opts.name_status) return;

    const parent_tree_oid: ?objects.Oid = if (commit.parent_count > 0)
        try resolveCommitTreeOid(repo, commit.parents[0])
    else
        null;

    const changes = try diffTreeObjects(repo, parent_tree_oid, commit.tree, pathspecs);
    defer freeTreeChanges(repo.allocator, changes);

    if (opts.name_status) {
        _ = try emitTreeChanges(repo, changes, .{
            .mode = .name_status,
            .quote_path = opts.quote_path,
            .nul_terminated = opts.nul_terminated,
            .filter_renames_only = opts.filter_renames_only,
            .detect_renames = opts.detect_renames,
            .ignore_all_space = opts.ignore_all_space,
        }, writer);
    } else if (opts.stat and opts.patch) {
        const sep = if (opts.pretty_tformat_short_iso) "---\n" else "\n";
        try emitDiffStatAndPatch(repo, changes, opts.quote_path, sep, writer);
    } else if (opts.stat) {
        try emitDiffStat(repo, changes, opts.quote_path, "\n", false, writer);
    } else if (opts.patch and changes.len > 0) {
        if (!opts.format_empty) try writer.writeByte('\n');
        _ = try emitTreeChanges(repo, changes, .{
            .mode = .patch,
            .quote_path = opts.quote_path,
            .nul_terminated = opts.nul_terminated,
            .filter_renames_only = opts.filter_renames_only,
            .detect_renames = opts.detect_renames,
            .ignore_all_space = opts.ignore_all_space,
        }, writer);
    }
}

/// Direct O(depth) lookup of a blob OID at `path` inside `tree_oid` without walking unrelated subtrees.
pub fn treeBlobAt(repo: Repo, tree_oid: objects.Oid, path: []const u8) !?objects.Oid {
    if (!worktree.validPath(path)) return error.UnsafeTreePath;
    var current_tree = tree_oid;
    var parts = std.mem.splitScalar(u8, path, '/');
    var depth: usize = 0;

    while (parts.next()) |part| : (depth += 1) {
        if (depth >= worktree.DirCache.max_depth) return error.PathTooDeep;
        const is_last = parts.peek() == null;
        const obj = try repo.object(current_tree);
        defer repo.allocator.free(obj.data);
        if (obj.kind != .tree) return error.InvalidTree;

        var found = false;
        var position: usize = 0;
        while (position < obj.data.len) {
            const rest = obj.data[position..];
            const space = std.mem.findScalar(u8, rest, ' ') orelse return error.InvalidTree;
            const zero = std.mem.findScalar(u8, rest, 0) orelse return error.InvalidTree;
            if (zero <= space or rest.len - zero - 1 < 20) return error.InvalidTree;
            const mode = try std.fmt.parseInt(u32, rest[0..space], 8);
            const name = rest[space + 1 .. zero];
            const oid: objects.Oid = rest[zero + 1 ..][0..20].*;
            position += zero + 21;

            if (!std.mem.eql(u8, name, part)) continue;
            if (is_last) {
                if (mode == 0o100644 or mode == 0o100755 or mode == 0o120000) return oid;
                return null;
            }
            if (mode == 0o40000) {
                current_tree = oid;
                found = true;
                break;
            }
            return null;
        }
        if (!found) return null;
    }
    return null;
}

const BlameCommit = struct {
    oid: objects.Oid,
    author: []u8,
    author_time: i64,
    author_tz: [5]u8,
    is_root: bool,
};

const BlameSlot = struct {
    commit_idx: ?usize,
    cur_line: usize,
};

fn addBlameCommit(
    allocator: std.mem.Allocator,
    commits: *std.ArrayList(BlameCommit),
    oid: objects.Oid,
    commit: graph.Commit,
) !usize {
    const author_copy = try allocator.dupe(u8, commit.author);
    errdefer allocator.free(author_copy);
    var tz_copy: [5]u8 = undefined;
    if (commit.author_tz.len == 5) {
        @memcpy(&tz_copy, commit.author_tz[0..5]);
    } else {
        @memcpy(&tz_copy, "+0000");
    }
    const idx = commits.items.len;
    try commits.append(allocator, .{
        .oid = oid,
        .author = author_copy,
        .author_time = commit.author_time,
        .author_tz = tz_copy,
        .is_root = commit.parent_count == 0,
    });
    return idx;
}

fn decimalWidth(n: usize) usize {
    var val = n;
    var width: usize = 1;
    while (val >= 10) : (width += 1) {
        val /= 10;
    }
    return width;
}

/// Runs first-parent line-level `git blame` for 1-indexed inclusive `[start_line, end_line]`.
pub fn runBlame(
    repo: Repo,
    rev_arg: ?[]const u8,
    path: []const u8,
    start_line: usize,
    end_line: usize,
    writer: *std.Io.Writer,
) !void {
    if (!worktree.validPath(path)) return error.UnsafeTreePath;
    const rev = rev_arg orelse "HEAD";
    const start_oid = try graph.resolveRev(repo, rev);
    const first_peeled = try graph.peelObject(repo, start_oid);

    var cur_oid = first_peeled.oid;
    var cur_commit_data: ?[]u8 = first_peeled.object.data;
    defer if (cur_commit_data) |bytes| repo.allocator.free(bytes);

    var cur_commit = try graph.parseCommitOf(repo, first_peeled.oid, first_peeled.object.data);
    var cur_blob_oid = (try treeBlobAt(repo, cur_commit.tree, path)) orelse return error.FileNotFound;

    const initial_blob_data = try loadBlobBytes(repo, cur_blob_oid);
    defer repo.allocator.free(initial_blob_data);
    const target_lines = try splitLines(repo.allocator, initial_blob_data);
    defer repo.allocator.free(target_lines);

    if (target_lines.len == 0) return;
    const first_l = if (start_line == 0) 1 else start_line;
    if (first_l > target_lines.len) return error.InvalidRange;
    const last_l = if (end_line == 0) target_lines.len else @min(end_line, target_lines.len);
    if (last_l < first_l) return error.InvalidRange;

    const range_len = last_l - first_l + 1;
    const slots = try repo.allocator.alloc(BlameSlot, range_len);
    defer repo.allocator.free(slots);
    for (slots, 0..) |*slot, i| {
        slot.* = .{ .commit_idx = null, .cur_line = (first_l - 1) + i };
    }

    var commits: std.ArrayList(BlameCommit) = .empty;
    defer {
        for (commits.items) |c| repo.allocator.free(c.author);
        commits.deinit(repo.allocator);
    }

    // Track current commit's blob (starts borrowing `initial_blob_data` / `target_lines`).
    var owned_cur_blob: ?[]u8 = null;
    defer if (owned_cur_blob) |bytes| repo.allocator.free(bytes);
    var owned_cur_lines: ?[]const []const u8 = null;
    defer if (owned_cur_lines) |lines| repo.allocator.free(lines);

    var cur_lines: []const []const u8 = target_lines;
    var unresolved: usize = range_len;

    for (0..graph.max_commits) |_| {
        if (unresolved == 0) break;

        if (cur_commit.parent_count == 0) {
            const c_idx = try addBlameCommit(repo.allocator, &commits, cur_oid, cur_commit);
            for (slots) |*slot| {
                if (slot.commit_idx == null) {
                    slot.commit_idx = c_idx;
                    unresolved -= 1;
                }
            }
            break;
        }

        const parent_oid = cur_commit.parents[0];
        const parent_obj = try repo.object(parent_oid);
        var parent_data: ?[]u8 = parent_obj.data;
        defer if (parent_data) |bytes| repo.allocator.free(bytes);
        if (parent_obj.kind != .commit) return error.NotCommit;
        const parent_commit = try graph.parseCommitOf(repo, parent_oid, parent_obj.data);

        const maybe_parent_blob = try treeBlobAt(repo, parent_commit.tree, path);
        const parent_blob_oid = maybe_parent_blob orelse {
            const c_idx = try addBlameCommit(repo.allocator, &commits, cur_oid, cur_commit);
            for (slots) |*slot| {
                if (slot.commit_idx == null) {
                    slot.commit_idx = c_idx;
                    unresolved -= 1;
                }
            }
            break;
        };

        if (!std.mem.eql(u8, &parent_blob_oid, &cur_blob_oid)) {
            const parent_blob_data = try loadBlobBytes(repo, parent_blob_oid);
            var owned_parent_blob: ?[]u8 = parent_blob_data;
            defer if (owned_parent_blob) |bytes| repo.allocator.free(bytes);

            const parent_lines = try splitLines(repo.allocator, parent_blob_data);
            var owned_parent_lines: ?[]const []const u8 = parent_lines;
            defer if (owned_parent_lines) |lines| repo.allocator.free(lines);

            var ld = try diffLines(repo.allocator, parent_lines, cur_lines);
            defer ld.deinit(repo.allocator);

            const cur_to_parent = try repo.allocator.alloc(?usize, cur_lines.len);
            defer repo.allocator.free(cur_to_parent);
            @memset(cur_to_parent, null);

            var p_idx: usize = 0;
            var c_idx_line: usize = 0;
            for (ld.ops) |op| {
                switch (op) {
                    .equal => {
                        cur_to_parent[c_idx_line] = p_idx;
                        p_idx += 1;
                        c_idx_line += 1;
                    },
                    .delete => p_idx += 1,
                    .insert => c_idx_line += 1,
                }
            }

            var blame_c_idx: ?usize = null;
            for (slots) |*slot| {
                if (slot.commit_idx != null) continue;
                if (cur_to_parent[slot.cur_line]) |mapped| {
                    slot.cur_line = mapped;
                } else {
                    const idx = blame_c_idx orelse blk: {
                        const created = try addBlameCommit(repo.allocator, &commits, cur_oid, cur_commit);
                        blame_c_idx = created;
                        break :blk created;
                    };
                    slot.commit_idx = idx;
                    unresolved -= 1;
                }
            }

            if (unresolved == 0) break;

            if (owned_cur_lines) |old_l| repo.allocator.free(old_l);
            owned_cur_lines = owned_parent_lines;
            owned_parent_lines = null;
            cur_lines = parent_lines;

            if (owned_cur_blob) |old_b| repo.allocator.free(old_b);
            owned_cur_blob = owned_parent_blob;
            owned_parent_blob = null;
            cur_blob_oid = parent_blob_oid;
        }

        if (cur_commit_data) |old_cd| repo.allocator.free(old_cd);
        cur_commit_data = parent_data;
        parent_data = null;
        cur_oid = parent_oid;
        cur_commit = parent_commit;
    }

    if (unresolved > 0) return error.TooManyCommits;

    var max_author_len: usize = 0;
    for (slots) |slot| {
        const c_idx = slot.commit_idx orelse return error.InvalidCommit;
        if (commits.items[c_idx].author.len > max_author_len) {
            max_author_len = commits.items[c_idx].author.len;
        }
    }
    const lineno_width = decimalWidth(last_l);

    var date_buf: [32]u8 = undefined;
    for (slots, 0..) |slot, idx| {
        const c_idx = slot.commit_idx orelse return error.InvalidCommit;
        const meta = commits.items[c_idx];
        const hex = objects.formatOid(meta.oid);
        const date_str = try formatBlameDate(meta.author_time, &meta.author_tz, &date_buf);
        const lineno = first_l + idx;
        const num_w = decimalWidth(lineno);

        if (meta.is_root) {
            try writer.print("^{s} ({s}", .{ hex[0..7], meta.author });
        } else {
            try writer.print("{s} ({s}", .{ hex[0..8], meta.author });
        }
        const author_pad = max_author_len - meta.author.len;
        for (0..author_pad) |_| try writer.writeByte(' ');
        try writer.print(" {s} ", .{date_str});
        for (0..lineno_width - num_w) |_| try writer.writeByte(' ');
        try writer.print("{d}) ", .{lineno});

        const raw_line = target_lines[(first_l - 1) + idx];
        const content = std.mem.trimEnd(u8, raw_line, "\n");
        try writer.writeAll(content);
        try writer.writeByte('\n');
    }
}

/// Returns true iff `commit_oid` modifies at least one path matching `pathspecs` relative to its first parent.
pub fn commitTouchesPathspecs(repo: Repo, commit_oid: objects.Oid, pathspecs: *const Pathspecs) !bool {
    return commitTouchesPathspecsCached(repo, commit_oid, pathspecs, null);
}

const LiteralEntry = struct {
    mode: u32,
    oid: objects.Oid,
};

fn isSimpleLiteralPathspec(pathspecs: *const Pathspecs) ?[]const u8 {
    if (pathspecs.len != 1 or pathspecs.has_exclude) return null;
    const spec = pathspecs.items[0];
    if (spec.exclude or spec.icase or spec.pattern.len == 0) return null;
    if (spec.pattern[spec.pattern.len - 1] == '/') return null;
    if (std.mem.findAny(u8, spec.pattern, "*?[\\") != null) return null;
    return spec.pattern;
}

fn lookupLiteralTreeEntry(
    repo: Repo,
    root_tree_oid: objects.Oid,
    path: []const u8,
    tree_cache: ?*TreeByteCache,
) !?LiteralEntry {
    var cur_tree = root_tree_oid;
    var parts = std.mem.splitScalar(u8, path, '/');
    var depth: usize = 0;
    while (parts.next()) |part| {
        depth += 1;
        if (depth > worktree.DirCache.max_depth) return error.PathTooDeep;
        const is_last = parts.peek() == null;
        const loaded: TreeByteCache.Loaded = if (tree_cache) |cache|
            try cache.getOrLoad(repo, cur_tree, null)
        else
            .{ .bytes = try loadTreeBytes(repo, cur_tree), .owned = true, .pinned_slot = null };
        defer if (loaded.owned) repo.allocator.free(loaded.bytes);

        var cursor: usize = 0;
        var found: ?LiteralEntry = null;
        const bytes = loaded.bytes;
        while (cursor < bytes.len) {
            const space = std.mem.findScalarPos(u8, bytes, cursor, ' ') orelse return error.InvalidTree;
            const nul = std.mem.findScalarPos(u8, bytes, space + 1, 0) orelse return error.InvalidTree;
            if (bytes.len - nul - 1 < 20) return error.InvalidTree;
            const name = bytes[space + 1 .. nul];
            const oid_start = nul + 1;
            const mode_bytes = bytes[cursor..space];
            cursor = oid_start + 20;
            if (name.len == part.len and std.mem.eql(u8, name, part)) {
                const mode = std.fmt.parseInt(u32, mode_bytes, 8) catch return error.InvalidTree;
                found = .{ .mode = mode, .oid = bytes[oid_start..][0..20].* };
                break;
            }
            if (name.len > 0 and part.len > 0 and name[0] > part[0]) break;
        }
        const entry = found orelse return null;
        if (is_last) return entry;
        if (entry.mode != 0o40000) return null;
        cur_tree = entry.oid;
    }
    return null;
}

/// Returns true iff `right_tree_oid` modifies at least one path matching `pathspecs` relative to `left_tree_oid`.
pub fn treesTouchPathspecsCached(
    repo: Repo,
    left_tree_oid: ?objects.Oid,
    right_tree_oid: objects.Oid,
    pathspecs: *const Pathspecs,
    tree_cache: ?*TreeByteCache,
) !bool {
    if (pathspecs.len == 0) return true;
    if (left_tree_oid) |left| {
        if (std.mem.eql(u8, &left, &right_tree_oid)) return false;
    }
    if (isSimpleLiteralPathspec(pathspecs)) |literal_path| {
        const right_ent = try lookupLiteralTreeEntry(repo, right_tree_oid, literal_path, tree_cache);
        const left_ent: ?LiteralEntry = if (left_tree_oid) |left|
            try lookupLiteralTreeEntry(repo, left, literal_path, tree_cache)
        else
            null;
        if (left_ent == null and right_ent == null) return false;
        const l = left_ent orelse return true;
        const r = right_ent orelse return true;
        return l.mode != r.mode or !std.mem.eql(u8, &l.oid, &r.oid);
    }
    return diffTreeObjectsImpl(repo, left_tree_oid, right_tree_oid, pathspecs, null, tree_cache);
}

/// Returns true iff `commit_oid` modifies at least one path matching `pathspecs` relative to its first parent.
pub fn commitTouchesPathspecsCached(
    repo: Repo,
    commit_oid: objects.Oid,
    pathspecs: *const Pathspecs,
    tree_cache: ?*TreeByteCache,
) !bool {
    if (pathspecs.len == 0) return true;

    var header: graph.CommitHeader = undefined;
    _ = try graph.peelCommitHeader(repo, commit_oid, &header);

    const parent_tree_oid: ?objects.Oid = if (header.parent_count > 0)
        try resolveCommitTreeOid(repo, header.parents[0])
    else
        null;

    return treesTouchPathspecsCached(repo, parent_tree_oid, header.tree, pathspecs, tree_cache);
}

pub const LogDiffMode = enum {
    none,
    stat,
    name_only,
    name_status,
};

/// Emits a per-commit diff summary (diffstat, name-only, or name-status) comparing
/// `commit_oid`'s first parent tree (or an empty tree for a root commit) to its tree.
pub const LogDiffFlags = struct {
    stat: bool = false,
    name_only: bool = false,
    name_status: bool = false,
    raw: bool = false,
    numstat: bool = false,
    nul_terminated: bool = false,
    quote_path: bool = true,
    detect_renames: bool = false,
    diff_merges_first_parent: bool = false,

    pub fn any(self: LogDiffFlags) bool {
        return self.stat or self.name_only or self.name_status or self.raw or self.numstat;
    }
};

/// Emits a per-commit diff summary from already-loaded commit bytes with optional tree cache.
/// Returns true iff at least one file changed (and diff output was written).
pub fn writeCommitDiffFromDataCached(
    repo: Repo,
    commit_oid: objects.Oid,
    commit_data: []const u8,
    flags: LogDiffFlags,
    pathspecs: *const Pathspecs,
    tree_cache: ?*TreeByteCache,
    writer: *std.Io.Writer,
) !bool {
    if (!flags.any()) return false;

    var header: graph.CommitHeader = undefined;
    try graph.parseHeaderOf(repo, commit_oid, commit_data, &header);
    if (header.parent_count > 1 and !flags.diff_merges_first_parent) return false;

    const parent_tree_oid: ?objects.Oid = if (header.parent_count > 0)
        try resolveCommitTreeOid(repo, header.parents[0])
    else
        null;

    const changes = try diffTreeObjectsCached(repo, parent_tree_oid, header.tree, pathspecs, tree_cache);
    defer freeTreeChanges(repo.allocator, changes);
    if (changes.len == 0) return false;

    if (flags.raw or flags.numstat) {
        try writer.writeByte('\n');
    }
    if (flags.raw) {
        _ = try emitTreeChanges(repo, changes, .{
            .mode = .raw,
            .quote_path = flags.quote_path,
            .nul_terminated = flags.nul_terminated,
            .detect_renames = flags.detect_renames,
        }, writer);
    }
    if (flags.numstat) {
        _ = try emitTreeChanges(repo, changes, .{
            .mode = .numstat,
            .quote_path = flags.quote_path,
            .nul_terminated = flags.nul_terminated,
            .detect_renames = flags.detect_renames,
        }, writer);
    }
    if (flags.stat) {
        _ = try emitTreeChanges(repo, changes, .{
            .mode = .stat,
            .quote_path = flags.quote_path,
            .nul_terminated = flags.nul_terminated,
            .detect_renames = flags.detect_renames,
        }, writer);
    }
    if (flags.name_only) {
        _ = try emitTreeChanges(repo, changes, .{
            .mode = .name_only,
            .quote_path = flags.quote_path,
            .nul_terminated = flags.nul_terminated,
            .detect_renames = flags.detect_renames,
        }, writer);
    }
    if (flags.name_status) {
        _ = try emitTreeChanges(repo, changes, .{
            .mode = .name_status,
            .quote_path = flags.quote_path,
            .nul_terminated = flags.nul_terminated,
            .detect_renames = flags.detect_renames,
        }, writer);
    }
    return true;
}

/// Emits a per-commit diff summary from already-loaded commit bytes.
/// Returns true iff at least one file changed (and diff output was written).
pub fn writeCommitDiffFromData(
    repo: Repo,
    commit_oid: objects.Oid,
    commit_data: []const u8,
    flags: LogDiffFlags,
    pathspecs: *const Pathspecs,
    writer: *std.Io.Writer,
) !bool {
    return writeCommitDiffFromDataCached(repo, commit_oid, commit_data, flags, pathspecs, null, writer);
}

/// Emits a per-commit diff summary supporting combined `--raw --numstat -z` as used by Paseo.
/// Returns true iff at least one file changed (and diff output was written).
pub fn writeCommitDiffWithFlags(
    repo: Repo,
    commit_oid: objects.Oid,
    flags: LogDiffFlags,
    pathspecs: *const Pathspecs,
    writer: *std.Io.Writer,
) !bool {
    if (!flags.any()) return false;
    const peeled = try graph.peelObject(repo, commit_oid);
    defer repo.allocator.free(peeled.object.data);
    return writeCommitDiffFromData(repo, peeled.oid, peeled.object.data, flags, pathspecs, writer);
}

pub fn writeCommitDiff(
    repo: Repo,
    commit_oid: objects.Oid,
    mode: LogDiffMode,
    pathspecs: *const Pathspecs,
    quote_path: bool,
    writer: *std.Io.Writer,
) !void {
    const flags: LogDiffFlags = switch (mode) {
        .none => return,
        .stat => .{ .stat = true, .quote_path = quote_path },
        .name_only => .{ .name_only = true, .quote_path = quote_path },
        .name_status => .{ .name_status = true, .quote_path = quote_path },
    };
    _ = try writeCommitDiffWithFlags(repo, commit_oid, flags, pathspecs, writer);
}

test "Pathspecs supports positive, exclude, icase, and glob semantics" {
    _ = &runDiff;
    _ = &runShow;
    _ = &runBlame;
    _ = &commitTouchesPathspecs;
    _ = &writeCommitDiff;

    const specs = try Pathspecs.parse(&.{
        ":(exclude,icase)*.pem",
        ":(icase,exclude).env",
        ":(exclude)secrets/**",
        ":!**/id_rsa",
        "src",
    });
    try std.testing.expect(try specs.matches("src/main.zig"));
    try std.testing.expect(try specs.matches("src/sub/diff.zig"));
    try std.testing.expect(!try specs.matches("README.md"));
    try std.testing.expect(!try specs.matches("src/cert.PEM"));
    try std.testing.expect(!try specs.matches("src/nested/key.pem"));
    try std.testing.expect(!try specs.matches("src/id_rsa"));

    const neg_only = try Pathspecs.parse(&.{
        ":(exclude,icase).env",
        ":(exclude,icase)*.pem",
        ":(exclude)secrets/**",
        ":!**/id_rsa",
    });
    try std.testing.expect(try neg_only.matches("README.md"));
    try std.testing.expect(!try neg_only.matches(".ENV"));
    try std.testing.expect(!try neg_only.matches(".env/local"));
    try std.testing.expect(!try neg_only.matches("deep/path/cert.Pem"));
    try std.testing.expect(!try neg_only.matches("secrets/api.txt"));
    try std.testing.expect(!try neg_only.matches("id_rsa"));
    try std.testing.expect(!try neg_only.matches("a/b/id_rsa"));

    const dot_spec = try Pathspecs.parse(&.{"."});
    try std.testing.expect(try dot_spec.matches("anything/at/all.zig"));

    try std.testing.expectError(error.InvalidPathspec, Pathspecs.parse(&.{":(unknown)foo"}));
}

test "diffLines and writeUnifiedHunks format standard Git hunks and no-newline markers" {
    const allocator = std.testing.allocator;

    // 1. Single-line modification omits `,1` in hunk header.
    {
        const old_lines = try splitLines(allocator, "hello\n");
        defer allocator.free(old_lines);
        const new_lines = try splitLines(allocator, "world\n");
        defer allocator.free(new_lines);
        var ld = try diffLines(allocator, old_lines, new_lines);
        defer ld.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 1), ld.insertions);
        try std.testing.expectEqual(@as(usize, 1), ld.deletions);

        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try writeUnifiedHunks(&out.writer, old_lines, new_lines, ld.ops);
        try std.testing.expectEqualStrings("@@ -1 +1 @@\n-hello\n+world\n", out.written());
    }

    // 2. Empty to 1-line file uses `-0,0 +1`.
    {
        const old_lines = try splitLines(allocator, "");
        defer allocator.free(old_lines);
        const new_lines = try splitLines(allocator, "first\n");
        defer allocator.free(new_lines);
        var ld = try diffLines(allocator, old_lines, new_lines);
        defer ld.deinit(allocator);

        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try writeUnifiedHunks(&out.writer, old_lines, new_lines, ld.ops);
        try std.testing.expectEqualStrings("@@ -0,0 +1 @@\n+first\n", out.written());
    }

    // 3. No newline at end of file marker.
    {
        const old_lines = try splitLines(allocator, "alpha\nbeta");
        defer allocator.free(old_lines);
        const new_lines = try splitLines(allocator, "alpha\nbeta\n");
        defer allocator.free(new_lines);
        var ld = try diffLines(allocator, old_lines, new_lines);
        defer ld.deinit(allocator);

        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try writeUnifiedHunks(&out.writer, old_lines, new_lines, ld.ops);
        try std.testing.expectEqualStrings(
            "@@ -1,2 +1,2 @@\n alpha\n-beta\n\\ No newline at end of file\n+beta\n",
            out.written(),
        );
    }
}

test "ISO-8601 strict and blame date formatting handle epoch, leap day, and timezones" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("1970-01-01T00:00:00Z", try formatIsoStrict(0, "+0000", &buf));
    try std.testing.expectEqualStrings("2023-11-14T22:13:20Z", try formatIsoStrict(1700000000, "+0000", &buf));
    try std.testing.expectEqualStrings("2023-11-14T15:13:20-07:00", try formatIsoStrict(1700000000, "-0700", &buf));
    try std.testing.expectEqualStrings("2024-02-29T12:00:00Z", try formatIsoStrict(1709208000, "+0000", &buf));
    try std.testing.expectEqualStrings("2024-02-29 20:00:00 +0800", try formatBlameDate(1709208000, "+0800", &buf));
    try std.testing.expectError(error.InvalidCommit, formatIsoStrict(0, "+9900", &buf));
}

test "isBinary and writePath match Git conventions" {
    try std.testing.expect(!isBinary("plain utf-8 text\n"));
    try std.testing.expect(isBinary("abc\x00def"));

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writePath(&out.writer, "src/main.zig", true);
    try std.testing.expectEqualStrings("src/main.zig", out.written());

    out.clearRetainingCapacity();
    try writePath(&out.writer, "dir/a\tb\"c", true);
    try std.testing.expectEqualStrings("\"dir/a\\tb\\\"c\"", out.written());

    out.clearRetainingCapacity();
    try writePath(&out.writer, "dir/a\tb\"c", false);
    try std.testing.expectEqualStrings("dir/a\tb\"c", out.written());
}

test "diffLines trims common prefix/suffix and handles Wyhash Myers core" {
    const allocator = std.testing.allocator;

    var base_buf: std.Io.Writer.Allocating = .init(allocator);
    defer base_buf.deinit();
    for (1..501) |i| {
        try base_buf.writer.print("line {d:0>3}\n", .{i});
    }
    const base_lines = try splitLines(allocator, base_buf.written());
    defer allocator.free(base_lines);

    // 1. Identical 500-line files: zero edits, empty hunks.
    {
        var ld = try diffLines(allocator, base_lines, base_lines);
        defer ld.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 0), ld.insertions);
        try std.testing.expectEqual(@as(usize, 0), ld.deletions);
        try std.testing.expectEqual(@as(usize, 500), ld.ops.len);

        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try writeUnifiedHunks(&out.writer, base_lines, base_lines, ld.ops);
        try std.testing.expectEqualStrings("", out.written());
    }

    // 2. 500-line file with 2 changed lines in the middle (lines 250-251).
    {
        var mod_buf: std.Io.Writer.Allocating = .init(allocator);
        defer mod_buf.deinit();
        for (1..501) |i| {
            if (i == 250) {
                try mod_buf.writer.writeAll("changed 250\n");
            } else if (i == 251) {
                try mod_buf.writer.writeAll("changed 251\n");
            } else {
                try mod_buf.writer.print("line {d:0>3}\n", .{i});
            }
        }
        const mod_lines = try splitLines(allocator, mod_buf.written());
        defer allocator.free(mod_lines);

        var ld = try diffLines(allocator, base_lines, mod_lines);
        defer ld.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 2), ld.insertions);
        try std.testing.expectEqual(@as(usize, 2), ld.deletions);
        try std.testing.expectEqual(@as(usize, 502), ld.ops.len);

        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try writeUnifiedHunks(&out.writer, base_lines, mod_lines, ld.ops);
        try std.testing.expectEqualStrings(
            "@@ -247,8 +247,8 @@ line 246\n" ++
                " line 247\n" ++
                " line 248\n" ++
                " line 249\n" ++
                "-line 250\n" ++
                "-line 251\n" ++
                "+changed 250\n" ++
                "+changed 251\n" ++
                " line 252\n" ++
                " line 253\n" ++
                " line 254\n",
            out.written(),
        );
    }

    // 3. Pure insertion in the middle of a 500-line file.
    {
        var ins_buf: std.Io.Writer.Allocating = .init(allocator);
        defer ins_buf.deinit();
        for (1..501) |i| {
            try ins_buf.writer.print("line {d:0>3}\n", .{i});
            if (i == 250) {
                try ins_buf.writer.writeAll("inserted a\ninserted b\n");
            }
        }
        const ins_lines = try splitLines(allocator, ins_buf.written());
        defer allocator.free(ins_lines);

        var ld = try diffLines(allocator, base_lines, ins_lines);
        defer ld.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 2), ld.insertions);
        try std.testing.expectEqual(@as(usize, 0), ld.deletions);
        try std.testing.expectEqual(@as(usize, 502), ld.ops.len);

        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try writeUnifiedHunks(&out.writer, base_lines, ins_lines, ld.ops);
        try std.testing.expectEqualStrings(
            "@@ -248,6 +248,8 @@ line 247\n" ++
                " line 248\n" ++
                " line 249\n" ++
                " line 250\n" ++
                "+inserted a\n" ++
                "+inserted b\n" ++
                " line 251\n" ++
                " line 252\n" ++
                " line 253\n",
            out.written(),
        );
    }

    // 4. Pure deletion in the middle of a 500-line file.
    {
        var del_buf: std.Io.Writer.Allocating = .init(allocator);
        defer del_buf.deinit();
        for (1..501) |i| {
            if (i == 250 or i == 251) continue;
            try del_buf.writer.print("line {d:0>3}\n", .{i});
        }
        const del_lines = try splitLines(allocator, del_buf.written());
        defer allocator.free(del_lines);

        var ld = try diffLines(allocator, base_lines, del_lines);
        defer ld.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 0), ld.insertions);
        try std.testing.expectEqual(@as(usize, 2), ld.deletions);
        try std.testing.expectEqual(@as(usize, 500), ld.ops.len);

        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try writeUnifiedHunks(&out.writer, base_lines, del_lines, ld.ops);
        try std.testing.expectEqualStrings(
            "@@ -247,8 +247,6 @@ line 246\n" ++
                " line 247\n" ++
                " line 248\n" ++
                " line 249\n" ++
                "-line 250\n" ++
                "-line 251\n" ++
                " line 252\n" ++
                " line 253\n" ++
                " line 254\n",
            out.written(),
        );
    }

    // 5. Trimmed middle >= 32 lines (61 old + 61 new) exercises Wyhash Myers path.
    {
        var wide_buf: std.Io.Writer.Allocating = .init(allocator);
        defer wide_buf.deinit();
        for (1..501) |i| {
            if (i == 200) {
                try wide_buf.writer.writeAll("wide changed 200\n");
            } else if (i == 260) {
                try wide_buf.writer.writeAll("wide changed 260\n");
            } else {
                try wide_buf.writer.print("line {d:0>3}\n", .{i});
            }
        }
        const wide_lines = try splitLines(allocator, wide_buf.written());
        defer allocator.free(wide_lines);

        var ld = try diffLines(allocator, base_lines, wide_lines);
        defer ld.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 2), ld.insertions);
        try std.testing.expectEqual(@as(usize, 2), ld.deletions);

        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try writeUnifiedHunks(&out.writer, base_lines, wide_lines, ld.ops);
        try std.testing.expectEqualStrings(
            "@@ -197,7 +197,7 @@ line 196\n" ++
                " line 197\n" ++
                " line 198\n" ++
                " line 199\n" ++
                "-line 200\n" ++
                "+wide changed 200\n" ++
                " line 201\n" ++
                " line 202\n" ++
                " line 203\n" ++
                "@@ -257,7 +257,7 @@ line 256\n" ++
                " line 257\n" ++
                " line 258\n" ++
                " line 259\n" ++
                "-line 260\n" ++
                "+wide changed 260\n" ++
                " line 261\n" ++
                " line 262\n" ++
                " line 263\n",
            out.written(),
        );
    }
}

test "compareGitTreeEntries follows Git tree sort order with virtual trailing slash" {
    _ = &diffTreeObjects;
    _ = &freeTreeChanges;

    // File "foo" < file "foo-bar" < dir "foo/" < file "foo0" < file "foo_bar"
    try std.testing.expectEqual(std.math.Order.lt, compareGitTreeEntries("foo", false, "foo-bar", false));
    try std.testing.expectEqual(std.math.Order.lt, compareGitTreeEntries("foo-bar", false, "foo", true));
    try std.testing.expectEqual(std.math.Order.gt, compareGitTreeEntries("foo", true, "foo-bar", false));
    try std.testing.expectEqual(std.math.Order.lt, compareGitTreeEntries("foo", true, "foo0", false));
    try std.testing.expectEqual(std.math.Order.lt, compareGitTreeEntries("foo", true, "foo_bar", false));
    try std.testing.expectEqual(std.math.Order.lt, compareGitTreeEntries("foo", false, "foo", true));
    try std.testing.expectEqual(std.math.Order.gt, compareGitTreeEntries("foo", true, "foo", false));
    try std.testing.expectEqual(std.math.Order.eq, compareGitTreeEntries("foo", true, "foo", true));
    try std.testing.expectEqual(std.math.Order.eq, compareGitTreeEntries("foo", false, "foo", false));
}

test "Pathspecs.mayMatchPrefix prunes unrelated subtrees soundly" {
    const pos = try Pathspecs.parse(&.{ "drivers/net/ethernet", ":(exclude)drivers/net/ethernet/vendor" });
    try std.testing.expect(pos.mayMatchPrefix(""));
    try std.testing.expect(pos.mayMatchPrefix("drivers"));
    try std.testing.expect(pos.mayMatchPrefix("drivers/net"));
    try std.testing.expect(pos.mayMatchPrefix("drivers/net/ethernet"));
    try std.testing.expect(pos.mayMatchPrefix("drivers/net/ethernet/intel"));
    try std.testing.expect(!pos.mayMatchPrefix("drivers/net/ethernet/vendor"));
    try std.testing.expect(!pos.mayMatchPrefix("drivers/net/ethernet/vendor/sub"));
    try std.testing.expect(!pos.mayMatchPrefix("drivers/gpu"));
    try std.testing.expect(!pos.mayMatchPrefix("arch"));
    try std.testing.expect(!pos.mayMatchPrefix("drivers2"));

    const icase = try Pathspecs.parse(&.{":(icase)SRC/MAIN.ZIG"});
    try std.testing.expect(icase.mayMatchPrefix("src"));
    try std.testing.expect(!icase.mayMatchPrefix("lib"));

    const glob = try Pathspecs.parse(&.{"*.zig"});
    try std.testing.expect(glob.mayMatchPrefix("any/dir"));

    const neg_only = try Pathspecs.parse(&.{":!secret"});
    try std.testing.expect(neg_only.mayMatchPrefix("src"));
    try std.testing.expect(!neg_only.mayMatchPrefix("secret"));
    try std.testing.expect(!neg_only.mayMatchPrefix("secret/nested"));
}
