// SPDX-License-Identifier: GPL-3.0-only
//! Git object identities and bounded pack-delta decoding.
const std = @import("std");
const sha1 = @import("sha1.zig");

pub const max_object_bytes: usize = 16 * 1024 * 1024;
pub const Oid = [20]u8;
pub const Kind = enum { blob, tree, commit, tag };
pub const DecodeError = error{ InvalidOid, TruncatedDelta, InvalidDelta, ObjectTooLarge, Overflow };

const hex_nibble: [256]u8 = blk: {
    var table: [256]u8 = @splat(0xff);
    var d: u8 = '0';
    while (d <= '9') : (d += 1) table[d] = d - '0';
    var l: u8 = 'a';
    while (l <= 'f') : (l += 1) table[l] = l - 'a' + 10;
    var u: u8 = 'A';
    while (u <= 'F') : (u += 1) table[u] = u - 'A' + 10;
    break :blk table;
};

const hex_pairs: [256][2]u8 = blk: {
    const digits = "0123456789abcdef";
    var table: [256][2]u8 = @splat(.{ 0, 0 });
    for (0..256) |i| {
        table[i] = .{ digits[i >> 4], digits[i & 0x0f] };
    }
    break :blk table;
};

pub fn parseOid(text: []const u8) DecodeError!Oid {
    if (text.len != 40) return error.InvalidOid;
    var oid: Oid = undefined;
    for (&oid, 0..) |*byte, i| {
        const hi = hex_nibble[text[i * 2]];
        const lo = hex_nibble[text[(i * 2) + 1]];
        if ((hi | lo) == 0xff) return error.InvalidOid;
        byte.* = (hi << 4) | lo;
    }
    return oid;
}

pub fn formatOidInto(oid: Oid, out: *[40]u8) void {
    const v: @Vector(16, u8) = oid[0..16].*;
    const v_4: @Vector(16, u3) = @splat(4);
    const v_mask: @Vector(16, u8) = @splat(0x0f);
    const v_zero: @Vector(16, u8) = @splat('0');
    const v_nine: @Vector(16, u8) = @splat(9);
    const v_off: @Vector(16, u8) = @splat(39);
    const v_nil: @Vector(16, u8) = @splat(0);

    const hi = v >> v_4;
    const lo = v & v_mask;
    const hi_hex = hi + v_zero + @select(u8, hi > v_nine, v_off, v_nil);
    const lo_hex = lo + v_zero + @select(u8, lo > v_nine, v_off, v_nil);

    const lo_mask: [16]i32 = .{ 0, -1, 1, -2, 2, -3, 3, -4, 4, -5, 5, -6, 6, -7, 7, -8 };
    const hi_mask: [16]i32 = .{ 8, -9, 9, -10, 10, -11, 11, -12, 12, -13, 13, -14, 14, -15, 15, -16 };
    out[0..16].* = @shuffle(u8, hi_hex, lo_hex, lo_mask);
    out[16..32].* = @shuffle(u8, hi_hex, lo_hex, hi_mask);

    out[32..34].* = hex_pairs[oid[16]];
    out[34..36].* = hex_pairs[oid[17]];
    out[36..38].* = hex_pairs[oid[18]];
    out[38..40].* = hex_pairs[oid[19]];
}

pub fn formatOid(oid: Oid) [40]u8 {
    var out: [40]u8 = undefined;
    formatOidInto(oid, &out);
    return out;
}

pub fn hash(kind: Kind, data: []const u8) !Oid {
    if (data.len > max_object_bytes) return error.ObjectTooLarge;
    var buffer: [64]u8 = undefined;
    const header = try std.mem.print(&buffer, "{s} {d}\x00", .{ @tagName(kind), data.len });
    var sha = sha1.Sha1.init();
    sha.update(header);
    sha.update(data);
    return sha.finalResult();
}

const Cursor = struct {
    bytes: []const u8,
    index: usize,

    fn byte(self: *Cursor) DecodeError!u8 {
        if (self.index >= self.bytes.len) return error.TruncatedDelta;
        const value = self.bytes[self.index];
        self.index += 1;
        return value;
    }

    fn size(self: *Cursor) DecodeError!usize {
        var value: u64 = 0;
        for (0..10) |i| {
            const b = try self.byte();
            if (i == 9 and (b & 0xfe) != 0) return error.Overflow;
            const shift = std.math.cast(u6, i * 7) orelse return error.Overflow;
            value |= @as(u64, b & 0x7f) << shift;
            if ((b & 0x80) == 0) {
                if (value > max_object_bytes) return error.ObjectTooLarge;
                return std.math.cast(usize, value) orelse error.Overflow;
            }
        }
        return error.Overflow;
    }
};

/// Copies `src` into `dst` (equal lengths, non-overlapping) using 16-byte SIMD vectors so
/// `-Osmall` (`ReleaseSmall`) does not fall back to `compiler_rt`'s byte-at-a-time `memcpy`.
pub fn copyBytes(dst: []u8, src: []const u8) void {
    std.debug.assert(dst.len == src.len);
    const len = dst.len;
    if (len >= 16) {
        var i: usize = 0;
        const limit = len - 16;
        while (i < limit) : (i += 16) {
            const v: @Vector(16, u8) = src[i..][0..16].*;
            dst[i..][0..16].* = v;
        }
        const tail: @Vector(16, u8) = src[limit..][0..16].*;
        dst[limit..][0..16].* = tail;
        return;
    }
    var i: usize = 0;
    if (len >= 8) {
        dst[0..8].* = src[0..8].*;
        dst[len - 8 ..][0..8].* = src[len - 8 ..][0..8].*;
        return;
    }
    if (len >= 4) {
        dst[0..4].* = src[0..4].*;
        dst[len - 4 ..][0..4].* = src[len - 4 ..][0..4].*;
        return;
    }
    while (i < len) : (i += 1) {
        dst[i] = src[i];
    }
}

/// Allocates a copy of `src` using `copyBytes`. Caller owns the returned slice.
pub fn dupeBytes(allocator: std.mem.Allocator, src: []const u8) ![]u8 {
    const out = try allocator.alloc(u8, src.len);
    copyBytes(out, src);
    return out;
}

/// Returns owned bytes, freed by the caller with allocator.
pub fn applyDelta(allocator: std.mem.Allocator, base: []const u8, delta: []const u8) ![]u8 {
    if (base.len > max_object_bytes or delta.len > max_object_bytes) return error.ObjectTooLarge;
    var cursor: Cursor = .{ .bytes = delta, .index = 0 };
    if (try cursor.size() != base.len) return error.InvalidDelta;
    const target_size = try cursor.size();
    const result = try allocator.alloc(u8, target_size);
    errdefer allocator.free(result);
    var written: usize = 0;
    while (cursor.index < delta.len) {
        const opcode = try cursor.byte();
        if ((opcode & 0x80) != 0) {
            var offset: u32 = 0;
            var length: u32 = 0;
            inline for (0..4) |i| {
                if ((opcode & (@as(u8, 1) << i)) != 0) {
                    offset |= @as(u32, try cursor.byte()) << (i * 8);
                }
            }
            inline for (0..3) |i| {
                if ((opcode & (@as(u8, 1) << (i + 4))) != 0) {
                    length |= @as(u32, try cursor.byte()) << (i * 8);
                }
            }
            if (length == 0) length = 0x10000;
            const start = std.math.cast(usize, offset) orelse return error.Overflow;
            const count = std.math.cast(usize, length) orelse return error.Overflow;
            if (start > base.len or count > base.len - start) return error.InvalidDelta;
            if (count > result.len - written) return error.InvalidDelta;
            copyBytes(result[written..][0..count], base[start..][0..count]);
            written += count;
        } else {
            if (opcode == 0) return error.InvalidDelta;
            const count: usize = opcode;
            if (count > delta.len - cursor.index or count > result.len - written) return error.InvalidDelta;
            copyBytes(result[written..][0..count], delta[cursor.index..][0..count]);
            written += count;
            cursor.index += count;
        }
    }
    if (written != target_size) return error.InvalidDelta;
    return result;
}

test "Git blob identity matches canonical SHA1" {
    const oid = try hash(.blob, "hello\n");
    try std.testing.expectEqualStrings("ce013625030ba8dba906f756967f9e9ca394464a", &formatOid(oid));
    try std.testing.expectEqual(oid, try parseOid(&formatOid(oid)));
    try std.testing.expectError(error.InvalidOid, parseOid("oops"));
    try std.testing.expectError(error.InvalidOid, parseOid("zz013625030ba8dba906f756967f9e9ca394464a"));
}

fn deltaCheck(allocator: std.mem.Allocator) !void {
    const value = try applyDelta(allocator, "hello", &.{ 5, 6, 0x90, 5, 1, '!' });
    defer allocator.free(value);
    try std.testing.expectEqualStrings("hello!", value);
}

test "delta copy and insertion have balanced ownership" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, deltaCheck, .{});
}

test "delta rejects malformed lengths opcodes and truncated copies" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.InvalidDelta, applyDelta(allocator, "hello", &.{ 4, 1, 1, 'a' }));
    try std.testing.expectError(error.InvalidDelta, applyDelta(allocator, "hello", &.{ 5, 1, 0 }));
    try std.testing.expectError(error.InvalidDelta, applyDelta(allocator, "hello", &.{ 5, 1, 0x90, 6 }));
    try std.testing.expectError(error.TruncatedDelta, applyDelta(allocator, "hello", &.{ 5, 1, 0x91 }));
    try std.testing.expectError(error.InvalidDelta, applyDelta(allocator, "hello", &.{ 5, 1, 2, 'a' }));
    try std.testing.expectError(error.ObjectTooLarge, applyDelta(allocator, "", &.{ 0, 0xff, 0xff, 0xff, 0x7f }));
}

test "bounded malformed delta inputs never escape validation" {
    var bytes: [32]u8 = undefined;
    for (0..256) |seed| {
        for (&bytes, 0..) |*byte, i| byte.* = @truncate(seed + i);
        const result = applyDelta(std.testing.allocator, "base", &bytes) catch continue;
        std.testing.allocator.free(result);
    }
}
