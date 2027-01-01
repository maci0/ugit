// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");

fn sectionHeaderMatches(header_inner: []const u8, target_section: []const u8) bool {
    const h = std.mem.trim(u8, header_inner, " \t");
    const t = std.mem.trim(u8, target_section, " \t");
    const h_q1 = std.mem.findScalar(u8, h, '"');
    const t_q1 = std.mem.findScalar(u8, t, '"');
    if (h_q1 == null and t_q1 == null) {
        return std.ascii.eqlIgnoreCase(h, t);
    }
    if (h_q1) |hq1| {
        const tq1 = t_q1 orelse return false;
        const h_sec = std.mem.trim(u8, h[0..hq1], " \t");
        const t_sec = std.mem.trim(u8, t[0..tq1], " \t");
        if (!std.ascii.eqlIgnoreCase(h_sec, t_sec)) return false;
        const h_q2 = std.mem.findScalarLast(u8, h, '"') orelse return false;
        const t_q2 = std.mem.findScalarLast(u8, t, '"') orelse return false;
        if (h_q2 <= hq1 or t_q2 <= tq1) return false;
        return std.mem.eql(u8, h[hq1 + 1 .. h_q2], t[tq1 + 1 .. t_q2]);
    }
    return false;
}

pub const Scalar = union(enum) {
    explicit: []const u8,
    implicit,
};

/// Borrows the last matching scalar entry from config, including a valueless key.
pub fn lookupScalar(config: []const u8, section: []const u8, key: []const u8, include_implicit: bool) ?Scalar {
    var active = false;
    var result: ?Scalar = null;
    var lines = std.mem.splitScalar(u8, config, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#' or line[0] == ';') continue;
        if (line[0] == '[') {
            active = std.mem.endsWith(u8, line, "]") and sectionHeaderMatches(line[1 .. line.len - 1], section);
            continue;
        }
        if (!active) continue;
        const name, const raw_value = std.mem.cutScalar(u8, line, '=') orelse {
            if (include_implicit and std.ascii.eqlIgnoreCase(line, key)) result = .implicit;
            continue;
        };
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, name, " \t"), key)) continue;
        var val = std.mem.trim(u8, raw_value, " \t");
        if (val.len >= 2 and val[0] == '"' and val[val.len - 1] == '"') {
            val = val[1 .. val.len - 1];
        }
        result = .{ .explicit = val };
    }
    return result;
}

/// Borrows a scalar value from config; caller retains the config bytes.
pub fn value(config: []const u8, section: []const u8, key: []const u8) ?[]const u8 {
    const entry = lookupScalar(config, section, key, false) orelse return null;
    return switch (entry) {
        .explicit => |text| text,
        .implicit => null,
    };
}

/// Git's boolean spellings for true; a missing value is false.
pub fn isTrue(raw: ?[]const u8) bool {
    const val = raw orelse return false;
    return std.ascii.eqlIgnoreCase(val, "true") or std.mem.eql(u8, val, "1") or std.ascii.eqlIgnoreCase(val, "yes") or std.ascii.eqlIgnoreCase(val, "on");
}

pub const Entry = struct {
    key: []u8,
    value: []const u8,
};

pub const max_entries: usize = 16384;

pub fn freeEntries(allocator: std.mem.Allocator, entries: []Entry) void {
    for (entries) |entry| allocator.free(entry.key);
    allocator.free(entries);
}

/// Parses all `section[.subsection].key = value` entries from Git config bytes.
/// Entry values borrow `config`; caller frees keys and slice via `freeEntries`.
pub fn parseEntries(allocator: std.mem.Allocator, config: []const u8) ![]Entry {
    var list: std.ArrayList(Entry) = .empty;
    errdefer {
        for (list.items) |entry| allocator.free(entry.key);
        list.deinit(allocator);
    }

    var sec_name: []const u8 = "";
    var sub_name: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, config, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#' or line[0] == ';') continue;
        if (line[0] == '[') {
            if (!std.mem.endsWith(u8, line, "]")) {
                sec_name = "";
                sub_name = null;
                continue;
            }
            const inner = std.mem.trim(u8, line[1 .. line.len - 1], " \t");
            if (std.mem.findScalar(u8, inner, '"')) |q1| {
                const q2 = std.mem.findScalarLast(u8, inner, '"') orelse {
                    sec_name = "";
                    sub_name = null;
                    continue;
                };
                if (q2 <= q1) {
                    sec_name = "";
                    sub_name = null;
                    continue;
                }
                sec_name = std.mem.trim(u8, inner[0..q1], " \t");
                sub_name = inner[q1 + 1 .. q2];
            } else {
                sec_name = inner;
                sub_name = null;
            }
            continue;
        }
        if (sec_name.len == 0) continue;
        const raw_key, const raw_val = std.mem.cutScalar(u8, line, '=') orelse .{ line, "true" };
        const var_name = std.mem.trim(u8, raw_key, " \t");
        if (var_name.len == 0) continue;
        var val = std.mem.trim(u8, raw_val, " \t");
        if (val.len >= 2 and val[0] == '"' and val[val.len - 1] == '"') {
            val = val[1 .. val.len - 1];
        }
        if (list.items.len >= max_entries) return error.InvalidConfig;
        const full_len = sec_name.len + 1 + (if (sub_name) |s| s.len + 1 else 0) + var_name.len;
        const key_buf = try allocator.alloc(u8, full_len);
        errdefer allocator.free(key_buf);
        var pos: usize = 0;
        for (sec_name) |c| {
            key_buf[pos] = std.ascii.toLower(c);
            pos += 1;
        }
        key_buf[pos] = '.';
        pos += 1;
        if (sub_name) |s| {
            @memcpy(key_buf[pos..][0..s.len], s);
            pos += s.len;
            key_buf[pos] = '.';
            pos += 1;
        }
        for (var_name) |c| {
            key_buf[pos] = std.ascii.toLower(c);
            pos += 1;
        }
        try list.append(allocator, .{ .key = key_buf, .value = val });
    }
    return list.toOwnedSlice(allocator);
}

/// Sets or appends `key = val` in Git config text. Caller frees returned bytes.
pub fn setOrAdd(allocator: std.mem.Allocator, config: []const u8, full_key: []const u8, new_val: []const u8, add_only: bool) ![]u8 {
    if (std.mem.findAny(u8, new_val, "\r\n\x00") != null) return error.InvalidConfig;
    if (std.mem.findAny(u8, full_key, "\r\n\x00") != null) return error.InvalidArguments;
    const first = std.mem.findScalar(u8, full_key, '.') orelse return error.InvalidArguments;
    const last = std.mem.findScalarLast(u8, full_key, '.') orelse return error.InvalidArguments;
    const sec = full_key[0..first];
    const var_name = full_key[last + 1 ..];
    if (sec.len == 0 or var_name.len == 0) return error.InvalidArguments;
    if (std.mem.findAny(u8, sec, "[]\"") != null or std.mem.findAny(u8, var_name, "=[]\"") != null) return error.InvalidArguments;
    if (first != last) {
        const sub = full_key[first + 1 .. last];
        if (std.mem.findAny(u8, sub, "\"\\") != null) return error.InvalidArguments;
    }

    var header_buf: [4096]u8 = undefined;
    const header = if (first == last)
        std.mem.print(&header_buf, "{s}", .{sec}) catch return error.InvalidConfig
    else
        std.mem.print(&header_buf, "{s} \"{s}\"", .{ sec, full_key[first + 1 .. last] }) catch return error.InvalidConfig;

    var last_section_line: ?usize = null;
    var last_key_line: ?usize = null;
    {
        var scan_in_section = false;
        var scan_lines = std.mem.splitScalar(u8, config, '\n');
        var line_no: usize = 0;
        while (scan_lines.next()) |raw| : (line_no += 1) {
            if (scan_lines.peek() == null and raw.len == 0) break;
            const trimmed = std.mem.trim(u8, raw, " \t\r");
            if (trimmed.len > 0 and trimmed[0] == '[') {
                const inner = if (std.mem.endsWith(u8, trimmed, "]")) trimmed[1 .. trimmed.len - 1] else "";
                scan_in_section = inner.len > 0 and sectionHeaderMatches(inner, header);
                if (scan_in_section) last_section_line = line_no;
                continue;
            }
            if (scan_in_section and !add_only) {
                if (std.mem.cutScalar(u8, trimmed, '=')) |kv| {
                    if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, kv[0], " \t"), var_name)) {
                        last_key_line = line_no;
                    }
                }
            }
        }
    }

    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();

    var in_target_last_section = false;
    var wrote = false;
    var lines = std.mem.splitScalar(u8, config, '\n');
    var line_no: usize = 0;
    while (lines.next()) |raw| : (line_no += 1) {
        if (lines.peek() == null and raw.len == 0) break;
        const trimmed = std.mem.trim(u8, raw, " \t\r");
        if (last_key_line) |target_key_line| {
            if (line_no == target_key_line) {
                try out.writer.print("\t{s} = {s}\n", .{ var_name, new_val });
                wrote = true;
                continue;
            }
            try out.writer.print("{s}\n", .{raw});
            continue;
        }
        if (trimmed.len > 0 and trimmed[0] == '[') {
            if (in_target_last_section and !wrote) {
                try out.writer.print("\t{s} = {s}\n", .{ var_name, new_val });
                wrote = true;
            }
            in_target_last_section = if (last_section_line) |ls| line_no == ls else false;
            try out.writer.print("{s}\n", .{raw});
            continue;
        }
        try out.writer.print("{s}\n", .{raw});
    }
    if (!wrote) {
        if (!in_target_last_section) {
            try out.writer.print("[{s}]\n", .{header});
        }
        try out.writer.print("\t{s} = {s}\n", .{ var_name, new_val });
    }
    return out.toOwnedSlice();
}

test "config values preserve subsection names and select last value" {
    try std.testing.expectEqualStrings("https://example/repo.git", value("[remote \"origin\"]\n url = https://example/repo.git\n", "remote \"origin\"", "url") orelse return error.MissingValue);
    try std.testing.expectEqualStrings("second", value("[core]\n x = first\n x = second\n", "core", "x") orelse return error.MissingValue);
    try std.testing.expectEqualStrings("a=b", value("[core]\n X = a=b \r\n x\n", "core", "x") orelse return error.MissingValue);
    try std.testing.expect(value("[other]\n x = no\n", "core", "x") == null);
    // Section name is case-insensitive while subsection name is case-sensitive.
    try std.testing.expectEqualStrings("upper", value("[REMOTE \"Origin\"]\n url = upper\n", "remote \"Origin\"", "url") orelse return error.MissingValue);
    try std.testing.expect(value("[REMOTE \"Origin\"]\n url = upper\n", "remote \"origin\"", "url") == null);
}

test "setOrAdd inserts into matching section before next header and rejects control chars" {
    const allocator = std.testing.allocator;
    const base = "[core]\n\tbare = false\n[other]\n\tflag = true\n";
    const updated = try setOrAdd(allocator, base, "core.autocrlf", "input", false);
    defer allocator.free(updated);
    try std.testing.expectEqualStrings("input", value(updated, "core", "autocrlf") orelse return error.MissingValue);
    try std.testing.expectEqualStrings("true", value(updated, "other", "flag") orelse return error.MissingValue);
    try std.testing.expectError(error.InvalidArguments, setOrAdd(allocator, base, "core.bad\n[evil]", "x", false));
    try std.testing.expectError(error.InvalidArguments, setOrAdd(allocator, base, "remote.a\"][core].url", "x", false));
    // Duplicate sections: last-value-wins must replace the later matching entry.
    const dup = "[core]\n\ta = 1\n[other]\n\tx = 0\n[core]\n\tb = 2\n";
    const updated_dup = try setOrAdd(allocator, dup, "core.b", "3", false);
    defer allocator.free(updated_dup);
    try std.testing.expectEqualStrings("3", value(updated_dup, "core", "b") orelse return error.MissingValue);
}
