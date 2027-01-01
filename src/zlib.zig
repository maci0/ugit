// SPDX-License-Identifier: GPL-3.0-only
//! Pure-Zig RFC 1950/1951 slice-to-slice zlib inflater for bounded in-memory decompression.
const std = @import("std");

pub const InflateError = error{
    BadZlibHeader,
    InvalidBlockType,
    InvalidDynamicHeader,
    InvalidHuffmanTree,
    InvalidSymbol,
    InvalidDistance,
    OutputTooLarge,
    OutputSizeMismatch,
    TruncatedInput,
    InvalidChecksum,
};

const max_code_bits: usize = 15;
const code_len_order = [19]u8{
    16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15,
};

const len_base = [29]u16{
    3,  4,  5,  6,  7,  8,  9,  10, 11,  13,  15,  17,  19,  23,  27,
    31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258,
};

const len_extra = [29]u4{
    0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2,
    2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0,
};

const dist_base = [30]u16{
    1,    2,    3,    4,    5,    7,    9,    13,    17,    25,
    33,   49,   65,   97,   129,  193,  257,  385,   513,   769,
    1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577,
};

const dist_extra = [30]u4{
    0, 0, 0,  0,  1,  1,  2,  2,  3,  3,
    4, 4, 5,  5,  6,  6,  7,  7,  8,  8,
    9, 9, 10, 10, 11, 11, 12, 12, 13, 13,
};

inline fn readIntFast(comptime T: type, bytes: *const [@sizeOf(T)]u8, comptime endian: std.builtin.Endian) T {
    const vec: @Vector(@sizeOf(T), u8) = bytes.*;
    const v: T = @bitCast(vec);
    return if (@import("builtin").cpu.arch.endian() == endian) v else @byteSwap(v);
}

const BitReader = struct {
    input: []const u8,
    pos: usize,
    bits: u64,
    nbits: u8,

    fn init(input: []const u8, start_pos: usize) BitReader {
        return .{
            .input = input,
            .pos = start_pos,
            .bits = 0,
            .nbits = 0,
        };
    }

    inline fn refill(self: *BitReader) void {
        if (self.nbits < 56 and self.input.len - self.pos >= 8) {
            const word = readIntFast(u64, self.input[self.pos..][0..8], .little);
            self.bits |= word << @as(u6, @truncate(self.nbits));
            self.pos += (63 - @as(usize, self.nbits)) >> 3;
            self.nbits |= 56;
            return;
        }
        while (self.nbits <= 55 and self.pos < self.input.len) {
            self.bits |= @as(u64, self.input[self.pos]) << @as(u6, @truncate(self.nbits));
            self.nbits += 8;
            self.pos += 1;
        }
    }

    /// Caller guarantees `self.input.len - self.pos >= 8` and `self.nbits < 56`.
    inline fn refillFast(self: *BitReader) void {
        const word = readIntFast(u64, self.input[self.pos..][0..8], .little);
        self.bits |= word << @as(u6, @truncate(self.nbits));
        self.pos += (63 - @as(usize, self.nbits)) >> 3;
        self.nbits |= 56;
    }

    inline fn takeBits(self: *BitReader, n: u6) InflateError!u32 {
        if (n == 0) return 0;
        if (self.nbits < n) {
            self.refill();
            if (self.nbits < n) return error.TruncatedInput;
        }
        const mask: u64 = (@as(u64, 1) << n) - 1;
        const val: u32 = @truncate(self.bits & mask);
        self.bits >>= n;
        self.nbits -= n;
        return val;
    }

    fn alignToByte(self: *BitReader) void {
        const unused_bytes: usize = self.nbits >> 3;
        self.pos -= unused_bytes;
        self.bits = 0;
        self.nbits = 0;
    }
};

/// Direct-only Huffman lookup table when max code length <= table_bits (e.g. fixed Huffman or precode).
fn DirectTable(comptime table_bits: u4) type {
    const table_size: usize = @as(usize, 1) << table_bits;
    const table_mask: u64 = table_size - 1;

    return struct {
        const Self = @This();
        table_mask: u64 = table_mask,
        lut: [table_size]u16,

        inline fn peekPrimary(self: *const Self, bits: u64) u16 {
            return self.lut[@as(usize, @truncate(bits & self.table_mask))];
        }

        inline fn decode(self: *const Self, br: *BitReader) InflateError!u16 {
            const entry = self.lut[@as(usize, @truncate(br.bits & self.table_mask))];
            const code_len: u6 = @truncate(entry & 0x0f);
            if (code_len == 0) {
                if (br.nbits == 0) return error.TruncatedInput;
                return error.InvalidSymbol;
            }
            if (code_len > br.nbits) return error.TruncatedInput;
            br.bits >>= code_len;
            br.nbits -= code_len;
            return entry >> 4;
        }

        /// Caller guarantees `br.nbits >= 15`.
        inline fn decodeFast(self: *const Self, br: *BitReader) InflateError!u16 {
            const entry = self.lut[@as(usize, @truncate(br.bits & self.table_mask))];
            const code_len: u6 = @truncate(entry & 0x0f);
            if (code_len == 0) return error.InvalidSymbol;
            br.bits >>= code_len;
            br.nbits -= code_len;
            return entry >> 4;
        }

        /// Finishes decoding a non-literal primary entry (`entry >= 0x1000`). Caller guarantees `br.nbits >= 15`.
        inline fn decodeFastSlowEntry(self: *const Self, br: *BitReader, entry: u16) InflateError!u16 {
            _ = self;
            const code_len: u6 = @truncate(entry & 0x0f);
            if (code_len == 0) return error.InvalidSymbol;
            br.bits >>= code_len;
            br.nbits -= code_len;
            return entry >> 4;
        }
    };
}

const entry_flag_literal: u32 = 0x8000_0000;
const entry_flag_subtable: u32 = 0x4000_0000;
const entry_flag_eob: u32 = 0x2000_0000;
const entry_flag_invalid: u32 = 0x1000_0000;

const bitrev8: [256]u8 = blk: {
    @setEvalBranchQuota(4000);
    var t: [256]u8 = @splat(0);
    for (0..256) |i| {
        t[i] = @bitReverse(@as(u8, @intCast(i)));
    }
    break :blk t;
};

inline fn bitReverse16(c: u16, shift: u4) usize {
    const rev: u16 = (@as(u16, bitrev8[c & 0xff]) << 8) | @as(u16, bitrev8[c >> 8]);
    return @as(usize, rev >> shift);
}

inline fn encodePredecodedEntry(comptime is_dist: bool, sym: usize, len: u4) u32 {
    if (is_dist) {
        if (sym >= 30) return entry_flag_invalid;
        return (@as(u32, dist_base[sym]) << 8) | (@as(u32, dist_extra[sym]) << 4) | @as(u32, len);
    }
    if (sym < 256) {
        const sym_u32 = std.math.cast(u32, sym) orelse return entry_flag_invalid;
        return entry_flag_literal | (sym_u32 << 8) | @as(u32, len);
    }
    if (sym == 256) {
        return entry_flag_eob | @as(u32, len);
    }
    if (sym <= 285) {
        const idx = sym - 257;
        return (@as(u32, len_base[idx]) << 8) | (@as(u32, len_extra[idx]) << 4) | @as(u32, len);
    }
    return entry_flag_invalid;
}

/// Direct pre-decoded u32 lookup table (for fixed Huffman tables).
fn PredecodedDirectTable(comptime table_bits: u4, comptime is_dist: bool) type {
    const table_size: usize = @as(usize, 1) << table_bits;
    const table_mask: u64 = table_size - 1;

    return struct {
        const Self = @This();
        lut: [table_size]u32,

        inline fn peekPrimary(self: *const Self, bits: u64) u32 {
            return self.lut[@as(usize, @truncate(bits & table_mask))];
        }

        inline fn resolveSubFast(self: *const Self, br: *BitReader, entry: u32) InflateError!u32 {
            _ = self;
            _ = br;
            return entry;
        }

        inline fn decodeTail(self: *const Self, br: *BitReader) InflateError!u32 {
            const entry = self.lut[@as(usize, @truncate(br.bits & table_mask))];
            if ((entry & entry_flag_invalid) != 0) {
                if (br.nbits == 0) return error.TruncatedInput;
                return if (is_dist) error.InvalidDistance else error.InvalidSymbol;
            }
            const code_len: u6 = @truncate(entry & 0x0f);
            if (code_len > br.nbits) return error.TruncatedInput;
            br.bits >>= code_len;
            br.nbits -= code_len;
            return entry;
        }
    };
}

/// Two-level pre-decoded u32 Huffman lookup table.
/// Entry encoding (u32):
/// - Literal (bit 31): bits 0..3 = code_len, bits 8..15 = literal byte.
/// - Subtable (bit 30): bits 0..3 = sub_bits, bits 8..18 = sub_offset in secondary.
/// - EOB (bit 29): bits 0..3 = code_len.
/// - Invalid (bit 28): invalid/empty entry.
/// - Match length / distance (top 4 bits 0): bits 0..3 = code_len, bits 4..7 = extra_bits, bits 8..23 = base.
fn TwoLevelTable(comptime primary_bits: u4, comptime secondary_cap: usize, comptime is_dist: bool) type {
    const primary_size: usize = @as(usize, 1) << primary_bits;
    const primary_mask: u64 = primary_size - 1;

    return struct {
        const Self = @This();
        table_mask: u64 = primary_mask,
        primary: [primary_size]u32,
        secondary: [secondary_cap]u32,

        inline fn peekPrimary(self: *const Self, bits: u64) u32 {
            return self.primary[@as(usize, @truncate(bits & self.table_mask))];
        }

        /// Resolves a subtable pointer entry (`entry & entry_flag_subtable != 0`). Caller guarantees `br.nbits >= 15`.
        inline fn resolveSubFast(self: *const Self, br: *BitReader, entry: u32) InflateError!u32 {
            br.bits >>= primary_bits;
            br.nbits -= primary_bits;
            const sub_bits: u6 = @truncate(entry & 0x0f);
            const sub_off: usize = (entry >> 8) & 0x7ff;
            const sub_mask: u64 = (@as(u64, 1) << sub_bits) - 1;
            const sub_idx = sub_off + @as(usize, @truncate(br.bits & sub_mask));
            if (sub_idx >= secondary_cap) return error.InvalidHuffmanTree;
            return self.secondary[sub_idx];
        }

        inline fn decodeTail(self: *const Self, br: *BitReader) InflateError!u32 {
            const entry = self.primary[@as(usize, @truncate(br.bits & self.table_mask))];
            if ((entry & entry_flag_subtable) == 0) {
                if ((entry & entry_flag_invalid) != 0) {
                    if (br.nbits == 0) return error.TruncatedInput;
                    return if (is_dist) error.InvalidDistance else error.InvalidSymbol;
                }
                const code_len: u6 = @truncate(entry & 0x0f);
                if (code_len > br.nbits) return error.TruncatedInput;
                br.bits >>= code_len;
                br.nbits -= code_len;
                return entry;
            }
            if (br.nbits <= primary_bits) return error.TruncatedInput;
            br.bits >>= primary_bits;
            br.nbits -= primary_bits;
            const sub_bits: u6 = @truncate(entry & 0x0f);
            const sub_off: usize = (entry >> 8) & 0x7ff;
            const sub_mask: u64 = (@as(u64, 1) << sub_bits) - 1;
            const sub_idx = sub_off + @as(usize, @truncate(br.bits & sub_mask));
            if (sub_idx >= secondary_cap) return error.InvalidHuffmanTree;
            const sub_entry = self.secondary[sub_idx];
            if ((sub_entry & entry_flag_invalid) != 0) {
                if (br.nbits == 0) return error.TruncatedInput;
                return if (is_dist) error.InvalidDistance else error.InvalidSymbol;
            }
            const sub_len: u6 = @truncate(sub_entry & 0x0f);
            if (sub_len > br.nbits) return error.TruncatedInput;
            br.bits >>= sub_len;
            br.nbits -= sub_len;
            return sub_entry;
        }
    };
}

const PrecodeTable = DirectTable(7);
const FixedLitTable = PredecodedDirectTable(9, false);
const FixedDstTable = PredecodedDirectTable(5, true);
const DynLitTable = TwoLevelTable(9, 512, false);
const PrefixLitTable = TwoLevelTable(7, 896, false);
const DynDstTable = TwoLevelTable(7, 640, true);

fn buildDirectTable(
    comptime table_bits: u4,
    out: *DirectTable(table_bits),
    lengths: []const u4,
) InflateError!void {
    var bl_count: [max_code_bits + 1]u16 = @splat(0);
    var max_len: usize = 0;
    for (lengths) |len| {
        if (len > table_bits) return error.InvalidHuffmanTree;
        if (len > 0) {
            bl_count[len] += 1;
            if (len > max_len) max_len = len;
        }
    }
    if (max_len == 0) return error.InvalidHuffmanTree;

    var left: i32 = 1;
    for (1..max_len + 1) |len| {
        left <<= 1;
        left -= @as(i32, bl_count[len]);
        if (left < 0) return error.InvalidHuffmanTree;
    }
    if (left != 0) return error.InvalidHuffmanTree;

    var next_code: [max_code_bits + 1]u16 = @splat(0);
    var code: u16 = 0;
    for (1..max_len + 1) |len| {
        code = (code + bl_count[len - 1]) << 1;
        next_code[len] = code;
    }

    const used_bits: u4 = @truncate(max_len);
    const used_size: usize = @as(usize, 1) << used_bits;
    out.table_mask = used_size - 1;
    for (lengths, 0..) |len, sym| {
        if (len == 0) continue;
        const c = next_code[len];
        next_code[len] += 1;
        const shift: u4 = @truncate(16 - @as(u5, len));
        const rev: usize = bitReverse16(c, shift);
        const step: usize = @as(usize, 1) << len;
        const sym_u16 = std.math.cast(u16, sym) orelse return error.InvalidHuffmanTree;
        const entry: u16 = (sym_u16 << 4) | @as(u16, len);
        var idx: usize = rev;
        while (idx < used_size) : (idx += step) {
            out.lut[idx] = entry;
        }
    }
}

fn buildPredecodedDirectTable(
    comptime table_bits: u4,
    comptime is_dist: bool,
    out: *PredecodedDirectTable(table_bits, is_dist),
    lengths: []const u4,
) InflateError!void {
    const table_size: usize = @as(usize, 1) << table_bits;

    var bl_count: [max_code_bits + 1]u16 = @splat(0);
    var max_len: usize = 0;
    for (lengths) |len| {
        if (len > table_bits) return error.InvalidHuffmanTree;
        if (len > 0) {
            bl_count[len] += 1;
            if (len > max_len) max_len = len;
        }
    }
    if (max_len == 0) return error.InvalidHuffmanTree;

    var left: i32 = 1;
    for (1..max_len + 1) |len| {
        left <<= 1;
        left -= @as(i32, bl_count[len]);
        if (left < 0) return error.InvalidHuffmanTree;
    }
    if (left != 0) return error.InvalidHuffmanTree;

    var next_code: [max_code_bits + 1]u16 = @splat(0);
    var code: u16 = 0;
    for (1..max_len + 1) |len| {
        code = (code + bl_count[len - 1]) << 1;
        next_code[len] = code;
    }

    for (lengths, 0..) |len, sym| {
        if (len == 0) continue;
        const c = next_code[len];
        next_code[len] += 1;
        const shift: u4 = @truncate(16 - @as(u5, len));
        const rev: usize = bitReverse16(c, shift);
        const step: usize = @as(usize, 1) << len;
        const entry = encodePredecodedEntry(is_dist, sym, len);
        var idx: usize = rev;
        while (idx < table_size) : (idx += step) {
            out.lut[idx] = entry;
        }
    }
}

fn buildTwoLevelTable(
    comptime primary_bits: u4,
    comptime secondary_cap: usize,
    comptime is_dist: bool,
    out: *TwoLevelTable(primary_bits, secondary_cap, is_dist),
    lengths: []const u4,
    allow_empty: bool,
    allow_single: bool,
) InflateError!void {
    const primary_size: usize = @as(usize, 1) << primary_bits;
    const primary_mask: usize = primary_size - 1;

    var bl_count: [max_code_bits + 1]u16 = @splat(0);
    var max_len: usize = 0;
    for (lengths) |len| {
        if (len > max_code_bits) return error.InvalidHuffmanTree;
        if (len > 0) {
            bl_count[len] += 1;
            if (len > max_len) max_len = len;
        }
    }
    if (max_len == 0) {
        if (allow_empty) {
            out.table_mask = 0;
            out.primary[0] = entry_flag_invalid;
            return;
        }
        return error.InvalidHuffmanTree;
    }

    var left: i32 = 1;
    for (1..max_len + 1) |len| {
        left <<= 1;
        left -= @as(i32, bl_count[len]);
        if (left < 0) return error.InvalidHuffmanTree;
    }
    if (left > 0) {
        if (!(allow_single and max_len == 1 and bl_count[1] == 1)) {
            return error.InvalidHuffmanTree;
        }
        out.table_mask = 1;
        out.primary[0] = entry_flag_invalid;
        out.primary[1] = entry_flag_invalid;
    }

    var next_code: [max_code_bits + 1]u16 = @splat(0);
    var code: u16 = 0;
    for (1..max_len + 1) |len| {
        code = (code + bl_count[len - 1]) << 1;
        next_code[len] = code;
    }

    if (max_len <= primary_bits) {
        const used_bits: u4 = @truncate(max_len);
        const used_size: usize = @as(usize, 1) << used_bits;
        out.table_mask = used_size - 1;
        for (lengths, 0..) |len, sym| {
            if (len == 0) continue;
            const c = next_code[len];
            next_code[len] += 1;
            const shift: u4 = @truncate(16 - @as(u5, len));
            const rev: usize = bitReverse16(c, shift);
            const step: usize = @as(usize, 1) << len;
            const entry = encodePredecodedEntry(is_dist, sym, len);
            var idx: usize = rev;
            while (idx < used_size) : (idx += step) {
                out.primary[idx] = entry;
            }
        }
        return;
    }

    out.table_mask = primary_mask;

    // Pass 1: fill primary direct entries and record only long symbols & active subtable prefixes.
    var sub_bits_for_prefix: [primary_size]u4 = @splat(0);
    var sub_prefixes: [primary_size]u16 = @splat(0);
    var sub_prefix_count: usize = 0;
    // Packed u32 per long symbol: bits 0..15 = rev, bits 16..19 = len, bits 20..31 = sym.
    var longs: [288]u32 = @splat(0);
    var long_count: usize = 0;
    for (lengths, 0..) |len, sym| {
        if (len == 0) continue;
        const c = next_code[len];
        next_code[len] += 1;
        const shift: u4 = @truncate(16 - @as(u5, len));
        const rev: usize = bitReverse16(c, shift);
        if (len <= primary_bits) {
            const step: usize = @as(usize, 1) << len;
            const entry = encodePredecodedEntry(is_dist, sym, len);
            var idx: usize = rev;
            while (idx < primary_size) : (idx += step) {
                out.primary[idx] = entry;
            }
        } else {
            const prefix = rev & primary_mask;
            const extra: u4 = len - primary_bits;
            if (sub_bits_for_prefix[prefix] == 0) {
                sub_prefixes[sub_prefix_count] = @intCast(prefix);
                sub_prefix_count += 1;
                sub_bits_for_prefix[prefix] = extra;
            } else if (extra > sub_bits_for_prefix[prefix]) {
                sub_bits_for_prefix[prefix] = extra;
            }
            if (long_count >= longs.len) return error.InvalidHuffmanTree;
            longs[long_count] = (@as(u32, @truncate(sym)) << 20) | (@as(u32, len) << 16) | @as(u32, @truncate(rev));
            long_count += 1;
        }
    }

    // Allocate secondary subtables only for prefixes that actually have long codes.
    var sub_used: usize = 0;
    for (sub_prefixes[0..sub_prefix_count]) |prefix_u16| {
        const prefix: usize = prefix_u16;
        const sb = sub_bits_for_prefix[prefix];
        const sub_size: usize = @as(usize, 1) << sb;
        if (sub_size > secondary_cap - sub_used) return error.InvalidHuffmanTree;
        const off_u32 = std.math.cast(u32, sub_used) orelse return error.InvalidHuffmanTree;
        if (off_u32 > 0x7ff) return error.InvalidHuffmanTree;
        out.primary[prefix] = entry_flag_subtable | (off_u32 << 8) | @as(u32, sb);
        sub_used += sub_size;
    }

    // Pass 2: populate secondary subtables for the recorded long symbols only.
    for (longs[0..long_count]) |packed_item| {
        const rev: usize = packed_item & 0xffff;
        const item_len: u4 = @truncate((packed_item >> 16) & 0x0f);
        const item_sym: usize = packed_item >> 20;
        const prefix = rev & primary_mask;
        const prim = out.primary[prefix];
        const sb: u4 = @truncate(prim & 0x0f);
        const sub_off: usize = (prim >> 8) & 0x7ff;
        const sub_size: usize = @as(usize, 1) << sb;
        const sub_len: u4 = item_len - primary_bits;
        const sub_rev: usize = rev >> primary_bits;
        const step: usize = @as(usize, 1) << sub_len;
        const entry = encodePredecodedEntry(is_dist, item_sym, sub_len);
        var idx: usize = sub_rev;
        while (idx < sub_size) : (idx += step) {
            out.secondary[sub_off + idx] = entry;
        }
    }
}

const fixed_lit_table: FixedLitTable = blk: {
    @setEvalBranchQuota(20000);
    var lengths: [288]u4 = @splat(0);
    for (0..144) |i| lengths[i] = 8;
    for (144..256) |i| lengths[i] = 9;
    for (256..280) |i| lengths[i] = 7;
    for (280..288) |i| lengths[i] = 8;
    var table: FixedLitTable = undefined;
    buildPredecodedDirectTable(9, false, &table, &lengths) catch @compileError("invalid fixed literal table");
    break :blk table;
};

const fixed_dst_table: FixedDstTable = blk: {
    @setEvalBranchQuota(4000);
    const lengths: [32]u4 = @splat(5);
    var table: FixedDstTable = undefined;
    buildPredecodedDirectTable(5, true, &table, &lengths) catch @compileError("invalid fixed distance table");
    break :blk table;
};

noinline fn decodeHuffmanBlock(
    comptime LitTable: type,
    comptime DstTable: type,
    comptime stop_at_full: bool,
    br: *BitReader,
    lit_table: *const LitTable,
    dst_table: *const DstTable,
    output: []u8,
    out_pos: *usize,
) InflateError!void {
    var local_br = br.*;
    defer br.* = local_br;
    var pos = out_pos.*;
    if (pos > output.len) return error.OutputTooLarge;

    // Fast path: >= 8 input bytes available and >= 274 output bytes remaining, so a single
    // 64-bit refill guarantees >= 56 bits (enough for lit + extra_len + dist + extra_dist <= 48 bits)
    // and no match or 16-byte speculative copy can overrun output. Every continuing iteration
    // advances `pos` by >= 1, so `pos <= out_fast_end` strictly bounds the loop.
    if (local_br.input.len >= 8 and output.len >= 274) {
        const in_fast_end = local_br.input.len - 8;
        const out_fast_end = output.len - 274;
        while (local_br.pos <= in_fast_end and pos <= out_fast_end) {
            local_br.refillFast();
            var entry = lit_table.peekPrimary(local_br.bits);
            if ((entry & entry_flag_literal) != 0) {
                const code_len: u6 = @truncate(entry & 0x0f);
                local_br.bits >>= code_len;
                local_br.nbits -= code_len;
                output[pos] = @truncate(entry >> 8);
                pos += 1;

                const entry2 = lit_table.peekPrimary(local_br.bits);
                if ((entry2 & entry_flag_literal) != 0) {
                    const code_len2: u6 = @truncate(entry2 & 0x0f);
                    local_br.bits >>= code_len2;
                    local_br.nbits -= code_len2;
                    output[pos] = @truncate(entry2 >> 8);
                    pos += 1;

                    const entry3 = lit_table.peekPrimary(local_br.bits);
                    if ((entry3 & entry_flag_literal) != 0) {
                        const code_len3: u6 = @truncate(entry3 & 0x0f);
                        local_br.bits >>= code_len3;
                        local_br.nbits -= code_len3;
                        output[pos] = @truncate(entry3 >> 8);
                        pos += 1;

                        const entry4 = lit_table.peekPrimary(local_br.bits);
                        if ((entry4 & entry_flag_literal) != 0) {
                            const code_len4: u6 = @truncate(entry4 & 0x0f);
                            local_br.bits >>= code_len4;
                            local_br.nbits -= code_len4;
                            output[pos] = @truncate(entry4 >> 8);
                            pos += 1;
                        }
                    }
                }
                continue;
            }
            if ((entry & entry_flag_subtable) != 0) {
                entry = try lit_table.resolveSubFast(&local_br, entry);
                if ((entry & entry_flag_literal) != 0) {
                    const code_len: u6 = @truncate(entry & 0x0f);
                    local_br.bits >>= code_len;
                    local_br.nbits -= code_len;
                    output[pos] = @truncate(entry >> 8);
                    pos += 1;
                    continue;
                }
            }
            if ((entry & entry_flag_eob) != 0) {
                const code_len: u6 = @truncate(entry & 0x0f);
                local_br.bits >>= code_len;
                local_br.nbits -= code_len;
                out_pos.* = pos;
                return;
            }
            if ((entry & entry_flag_invalid) != 0) return error.InvalidSymbol;

            const len_code_bits: u6 = @truncate(entry & 0x0f);
            local_br.bits >>= len_code_bits;
            local_br.nbits -= len_code_bits;
            const extra_len_bits: u6 = @truncate((entry >> 4) & 0x0f);
            const extra_len_mask: u64 = (@as(u64, 1) << extra_len_bits) - 1;
            const extra_len: usize = @truncate(local_br.bits & extra_len_mask);
            local_br.bits >>= extra_len_bits;
            local_br.nbits -= extra_len_bits;
            const length: usize = @as(usize, (entry >> 8) & 0x1ff) + extra_len;

            var d_entry = dst_table.peekPrimary(local_br.bits);
            if ((d_entry & entry_flag_subtable) != 0) {
                d_entry = try dst_table.resolveSubFast(&local_br, d_entry);
            }
            if ((d_entry & entry_flag_invalid) != 0) return error.InvalidDistance;
            const dist_code_bits: u6 = @truncate(d_entry & 0x0f);
            local_br.bits >>= dist_code_bits;
            local_br.nbits -= dist_code_bits;
            const extra_dist_bits: u6 = @truncate((d_entry >> 4) & 0x0f);
            const extra_dist_mask: u64 = (@as(u64, 1) << extra_dist_bits) - 1;
            const extra_dist: usize = @truncate(local_br.bits & extra_dist_mask);
            local_br.bits >>= extra_dist_bits;
            local_br.nbits -= extra_dist_bits;
            const dist: usize = @as(usize, (d_entry >> 8) & 0xffff) + extra_dist;
            if (dist > pos) return error.InvalidDistance;

            if (dist >= 16) {
                var copied: usize = 0;
                while (copied < length) : (copied += 16) {
                    const v: @Vector(16, u8) = output[pos - dist + copied ..][0..16].*;
                    output[pos + copied ..][0..16].* = v;
                }
            } else if (dist >= 8) {
                var copied: usize = 0;
                while (copied < length) : (copied += 8) {
                    output[pos + copied ..][0..8].* = output[pos - dist + copied ..][0..8].*;
                }
            } else if (dist == 1) {
                @memset(output[pos..][0..length], output[pos - 1]);
            } else {
                var i: usize = 0;
                while (i < length) : (i += 1) {
                    output[pos + i] = output[pos - dist + i];
                }
            }
            pos += length;
        }
    }

    // Mid-path: >= 8 input bytes remain (so refillFast guarantees >= 56 bits with no per-symbol
    // nbits checks), while output has < 274 bytes remaining (small trees, prefixes, stream tail).
    if (local_br.input.len >= 8) {
        const in_fast_end = local_br.input.len - 8;
        while (local_br.pos <= in_fast_end) {
            if (stop_at_full and pos >= output.len) {
                out_pos.* = pos;
                return;
            }
            local_br.refillFast();
            var entry = lit_table.peekPrimary(local_br.bits);
            if ((entry & entry_flag_literal) != 0) {
                const code_len: u6 = @truncate(entry & 0x0f);
                local_br.bits >>= code_len;
                local_br.nbits -= code_len;
                if (pos >= output.len) return error.OutputTooLarge;
                output[pos] = @truncate(entry >> 8);
                pos += 1;

                if (output.len - pos >= 3) {
                    const entry2 = lit_table.peekPrimary(local_br.bits);
                    if ((entry2 & entry_flag_literal) != 0) {
                        const code_len2: u6 = @truncate(entry2 & 0x0f);
                        local_br.bits >>= code_len2;
                        local_br.nbits -= code_len2;
                        output[pos] = @truncate(entry2 >> 8);
                        pos += 1;

                        const entry3 = lit_table.peekPrimary(local_br.bits);
                        if ((entry3 & entry_flag_literal) != 0) {
                            const code_len3: u6 = @truncate(entry3 & 0x0f);
                            local_br.bits >>= code_len3;
                            local_br.nbits -= code_len3;
                            output[pos] = @truncate(entry3 >> 8);
                            pos += 1;

                            const entry4 = lit_table.peekPrimary(local_br.bits);
                            if ((entry4 & entry_flag_literal) != 0) {
                                const code_len4: u6 = @truncate(entry4 & 0x0f);
                                local_br.bits >>= code_len4;
                                local_br.nbits -= code_len4;
                                output[pos] = @truncate(entry4 >> 8);
                                pos += 1;
                            }
                        }
                    }
                }
                continue;
            }
            if ((entry & entry_flag_subtable) != 0) {
                entry = try lit_table.resolveSubFast(&local_br, entry);
                if ((entry & entry_flag_literal) != 0) {
                    const code_len: u6 = @truncate(entry & 0x0f);
                    local_br.bits >>= code_len;
                    local_br.nbits -= code_len;
                    if (pos >= output.len) return error.OutputTooLarge;
                    output[pos] = @truncate(entry >> 8);
                    pos += 1;
                    continue;
                }
            }
            if ((entry & entry_flag_eob) != 0) {
                const code_len: u6 = @truncate(entry & 0x0f);
                local_br.bits >>= code_len;
                local_br.nbits -= code_len;
                out_pos.* = pos;
                return;
            }
            if ((entry & entry_flag_invalid) != 0) return error.InvalidSymbol;

            const len_code_bits: u6 = @truncate(entry & 0x0f);
            local_br.bits >>= len_code_bits;
            local_br.nbits -= len_code_bits;
            const extra_len_bits: u6 = @truncate((entry >> 4) & 0x0f);
            const extra_len_mask: u64 = (@as(u64, 1) << extra_len_bits) - 1;
            const extra_len: usize = @truncate(local_br.bits & extra_len_mask);
            local_br.bits >>= extra_len_bits;
            local_br.nbits -= extra_len_bits;
            const raw_length: usize = @as(usize, (entry >> 8) & 0x1ff) + extra_len;
            const remaining = output.len - pos;
            if (!stop_at_full and raw_length > remaining) return error.OutputTooLarge;
            const length: usize = if (stop_at_full) @min(raw_length, remaining) else raw_length;

            var d_entry = dst_table.peekPrimary(local_br.bits);
            if ((d_entry & entry_flag_subtable) != 0) {
                d_entry = try dst_table.resolveSubFast(&local_br, d_entry);
            }
            if ((d_entry & entry_flag_invalid) != 0) return error.InvalidDistance;
            const dist_code_bits: u6 = @truncate(d_entry & 0x0f);
            local_br.bits >>= dist_code_bits;
            local_br.nbits -= dist_code_bits;
            const extra_dist_bits: u6 = @truncate((d_entry >> 4) & 0x0f);
            const extra_dist_mask: u64 = (@as(u64, 1) << extra_dist_bits) - 1;
            const extra_dist: usize = @truncate(local_br.bits & extra_dist_mask);
            local_br.bits >>= extra_dist_bits;
            local_br.nbits -= extra_dist_bits;
            const dist: usize = @as(usize, (d_entry >> 8) & 0xffff) + extra_dist;
            if (dist > pos) return error.InvalidDistance;

            copyMatchSafe(output, pos, dist, length);
            pos += length;
            if (stop_at_full and pos >= output.len) {
                out_pos.* = pos;
                return;
            }
        }
    }

    const tail_max = output.len - pos;
    var tail_step: usize = 0;
    while (tail_step <= tail_max) : (tail_step += 1) {
        if (stop_at_full and pos >= output.len) {
            out_pos.* = pos;
            return;
        }
        if (local_br.nbits < 15) local_br.refill();
        const entry = try lit_table.decodeTail(&local_br);
        if ((entry & entry_flag_literal) != 0) {
            if (pos >= output.len) return error.OutputTooLarge;
            output[pos] = @truncate(entry >> 8);
            pos += 1;
            continue;
        }
        if ((entry & entry_flag_eob) != 0) {
            out_pos.* = pos;
            return;
        }
        const extra_len_bits: u6 = @truncate((entry >> 4) & 0x0f);
        if (extra_len_bits > 0) {
            if (local_br.nbits < extra_len_bits) local_br.refill();
            if (extra_len_bits > local_br.nbits) return error.TruncatedInput;
        }
        const extra_len_mask: u64 = (@as(u64, 1) << extra_len_bits) - 1;
        const extra_len: usize = @truncate(local_br.bits & extra_len_mask);
        local_br.bits >>= extra_len_bits;
        local_br.nbits -= extra_len_bits;
        const raw_length: usize = @as(usize, (entry >> 8) & 0x1ff) + extra_len;
        const remaining = output.len - pos;
        if (!stop_at_full and raw_length > remaining) return error.OutputTooLarge;
        const length: usize = if (stop_at_full) @min(raw_length, remaining) else raw_length;

        if (local_br.nbits < 28) local_br.refill();
        const d_entry = try dst_table.decodeTail(&local_br);
        const extra_dist_bits: u6 = @truncate((d_entry >> 4) & 0x0f);
        if (extra_dist_bits > local_br.nbits) return error.TruncatedInput;
        const extra_dist_mask: u64 = (@as(u64, 1) << extra_dist_bits) - 1;
        const extra_dist: usize = @truncate(local_br.bits & extra_dist_mask);
        local_br.bits >>= extra_dist_bits;
        local_br.nbits -= extra_dist_bits;
        const dist: usize = @as(usize, (d_entry >> 8) & 0xffff) + extra_dist;
        if (dist > pos) return error.InvalidDistance;

        copyMatchSafe(output, pos, dist, length);
        pos += length;
        if (stop_at_full and pos >= output.len) {
            out_pos.* = pos;
            return;
        }
    }
    return error.OutputTooLarge;
}

inline fn copyMatchSafe(output: []u8, pos: usize, dist: usize, length: usize) void {
    if (dist >= length) {
        if (length <= 8 and output.len - pos >= 8 and dist >= 8) {
            output[pos..][0..8].* = output[pos - dist ..][0..8].*;
        } else {
            copyBytes(output[pos..][0..length], output[pos - dist ..][0..length]);
        }
    } else if (dist == 1) {
        @memset(output[pos..][0..length], output[pos - 1]);
    } else if (dist >= 4) {
        var copied: usize = 0;
        while (copied < length) {
            const step_len = @min(dist, length - copied);
            copyBytes(output[pos + copied ..][0..step_len], output[pos + copied - dist ..][0..step_len]);
            copied += step_len;
        }
    } else {
        var i: usize = 0;
        while (i < length) : (i += 1) {
            output[pos + i] = output[pos - dist + i];
        }
    }
}

fn copyBytes(dst: []u8, src: []const u8) void {
    std.debug.assert(dst.len == src.len);
    var i: usize = 0;
    const len = dst.len;
    while (len - i >= 16) : (i += 16) {
        const v: @Vector(16, u8) = src[i..][0..16].*;
        dst[i..][0..16].* = v;
    }
    if (len - i >= 8) {
        dst[i..][0..8].* = src[i..][0..8].*;
        i += 8;
    }
    if (len - i >= 4) {
        dst[i..][0..4].* = src[i..][0..4].*;
        i += 4;
    }
    while (i < len) : (i += 1) {
        dst[i] = src[i];
    }
}

fn decodeDynamicBlock(comptime stop_at_full: bool, br: *BitReader, output: []u8, out_pos: *usize) InflateError!void {
    const hlit: usize = (try br.takeBits(5)) + 257;
    const hdist: usize = (try br.takeBits(5)) + 1;
    const hclen: usize = (try br.takeBits(4)) + 4;
    if (hlit > 286 or hdist > 30) return error.InvalidDynamicHeader;

    var cl_lengths: [19]u4 = @splat(0);
    for (0..hclen) |i| {
        cl_lengths[code_len_order[i]] = @truncate(try br.takeBits(3));
    }
    var precode: PrecodeTable = undefined;
    try buildDirectTable(7, &precode, &cl_lengths);

    const total_codes = hlit + hdist;
    var code_lengths: [286 + 30]u4 = @splat(0);
    var i: usize = 0;
    while (i < total_codes) {
        if (br.nbits < 14) br.refill();
        const sym = try precode.decode(br);
        if (sym < 16) {
            code_lengths[i] = @truncate(sym);
            i += 1;
        } else if (sym == 16) {
            if (i == 0) return error.InvalidDynamicHeader;
            const repeat: usize = (try br.takeBits(2)) + 3;
            if (repeat > total_codes - i) return error.InvalidDynamicHeader;
            const prev = code_lengths[i - 1];
            @memset(code_lengths[i .. i + repeat], prev);
            i += repeat;
        } else if (sym == 17) {
            const repeat: usize = (try br.takeBits(3)) + 3;
            if (repeat > total_codes - i) return error.InvalidDynamicHeader;
            @memset(code_lengths[i .. i + repeat], 0);
            i += repeat;
        } else if (sym == 18) {
            const repeat: usize = (try br.takeBits(7)) + 11;
            if (repeat > total_codes - i) return error.InvalidDynamicHeader;
            @memset(code_lengths[i .. i + repeat], 0);
            i += repeat;
        } else {
            return error.InvalidDynamicHeader;
        }
    }

    if (code_lengths[256] == 0) return error.InvalidHuffmanTree;

    if (stop_at_full) {
        var lit_table: PrefixLitTable = undefined;
        try buildTwoLevelTable(7, 896, false, &lit_table, code_lengths[0..hlit], false, true);
        var dst_table: DynDstTable = undefined;
        try buildTwoLevelTable(7, 640, true, &dst_table, code_lengths[hlit .. hlit + hdist], true, true);
        try decodeHuffmanBlock(PrefixLitTable, DynDstTable, true, br, &lit_table, &dst_table, output, out_pos);
    } else {
        var lit_table: DynLitTable = undefined;
        try buildTwoLevelTable(9, 512, false, &lit_table, code_lengths[0..hlit], false, true);
        var dst_table: DynDstTable = undefined;
        try buildTwoLevelTable(7, 640, true, &dst_table, code_lengths[hlit .. hlit + hdist], true, true);
        try decodeHuffmanBlock(DynLitTable, DynDstTable, false, br, &lit_table, &dst_table, output, out_pos);
    }
}

/// Updates an existing Adler-32 checksum with `bytes` using 16-byte u16-lane SIMD accumulation.
pub fn adler32Update(initial: u32, bytes: []const u8) u32 {
    const w_lo: @Vector(8, u16) = .{ 16, 15, 14, 13, 12, 11, 10, 9 };
    const w_hi: @Vector(8, u16) = .{ 8, 7, 6, 5, 4, 3, 2, 1 };
    var a: u32 = initial & 0xffff;
    var b: u32 = initial >> 16;
    var offset: usize = 0;
    while (offset < bytes.len) {
        // 5376 = 21 * 256 <= 5552 (Adler-32 NMAX): a and b cannot overflow u32 before modulo.
        const chunk_len = @min(bytes.len - offset, 5376);
        const chunk = bytes[offset..][0..chunk_len];
        var i: usize = 0;
        while (chunk_len - i >= 16) {
            // Up to 16 iterations of 16 bytes (256B): max lane of lo_sum/hi_sum is 16*255 = 4080,
            // max lane of lo_prev+hi_prev is 2*120*255 = 61200, max lane of lo_sum*w_lo is 4080*16 = 65280 <= 65535.
            const inner_blocks: usize = @min((chunk_len - i) / 16, 16);
            const inner_bytes: u32 = @intCast(inner_blocks * 16);
            b += a * inner_bytes;
            var lo_sum: @Vector(8, u16) = @splat(0);
            var hi_sum: @Vector(8, u16) = @splat(0);
            var lo_prev: @Vector(8, u16) = @splat(0);
            var hi_prev: @Vector(8, u16) = @splat(0);
            const inner_end = i + inner_blocks * 16;
            while (i < inner_end) : (i += 16) {
                const v_lo: @Vector(8, u8) = chunk[i..][0..8].*;
                const v_hi: @Vector(8, u8) = chunk[i + 8 ..][0..8].*;
                lo_prev +%= lo_sum;
                hi_prev +%= hi_sum;
                lo_sum +%= v_lo;
                hi_sum +%= v_hi;
            }
            const sum_u32: @Vector(8, u32) = lo_sum + hi_sum;
            const prev_u32: @Vector(8, u32) = lo_prev + hi_prev;
            const w_lo_u32: @Vector(8, u32) = lo_sum * w_lo;
            const w_hi_u32: @Vector(8, u32) = hi_sum * w_hi;
            a += @reduce(.Add, sum_u32);
            b += @reduce(.Add, prev_u32) * 16 + @reduce(.Add, w_lo_u32 + w_hi_u32);
        }
        while (i < chunk_len) : (i += 1) {
            a += chunk[i];
            b += a;
        }
        a %= 65521;
        b %= 65521;
        offset += chunk_len;
    }
    return (b << 16) | a;
}

fn adler32(bytes: []const u8) u32 {
    return adler32Update(1, bytes);
}

/// Inflates a zlib-framed stream from `input` into `output`, requiring the decompressed length to
/// match `output.len` exactly and verifying the Adler-32 trailer. Returns exact bytes consumed from `input`.
pub fn inflateExact(input: []const u8, output: []u8) InflateError!usize {
    return (try inflateStream(input, output, true)).consumed;
}

/// Returns the initialized length within caller-owned output after checksum verification.
pub fn inflateBounded(input: []const u8, output: []u8) InflateError!usize {
    return (try inflateStream(input, output, false)).written;
}

const InflateResult = struct { consumed: usize, written: usize };

fn inflateStream(input: []const u8, output: []u8, exact: bool) InflateError!InflateResult {
    if (input.len < 2) return error.TruncatedInput;
    const cmf = input[0];
    const flg = input[1];
    if ((cmf & 0x0f) != 8 or (cmf >> 4) > 7) return error.BadZlibHeader;
    if ((@as(u16, cmf) * 256 + @as(u16, flg)) % 31 != 0) return error.BadZlibHeader;
    if ((flg & 0x20) != 0) return error.BadZlibHeader;

    var br = BitReader.init(input, 2);
    var out_pos: usize = 0;

    var bfinal: u32 = 0;
    for (0..input.len) |_| {
        bfinal = try br.takeBits(1);
        const btype = try br.takeBits(2);
        switch (btype) {
            0 => {
                br.alignToByte();
                if (br.input.len - br.pos < 4) return error.TruncatedInput;
                const len = readIntFast(u16, br.input[br.pos..][0..2], .little);
                const nlen = readIntFast(u16, br.input[br.pos + 2 ..][0..2], .little);
                if (len != ~nlen) return error.InvalidBlockType;
                br.pos += 4;
                if (br.input.len - br.pos < len) return error.TruncatedInput;
                if (len > output.len - out_pos) return error.OutputTooLarge;
                copyBytes(output[out_pos..][0..len], br.input[br.pos..][0..len]);
                br.pos += len;
                out_pos += len;
            },
            1 => try decodeHuffmanBlock(FixedLitTable, FixedDstTable, false, &br, &fixed_lit_table, &fixed_dst_table, output, &out_pos),
            2 => try decodeDynamicBlock(false, &br, output, &out_pos),
            else => return error.InvalidBlockType,
        }
        if (bfinal != 0) break;
    }
    if (bfinal == 0) return error.TruncatedInput;

    if (exact and out_pos != output.len) return error.OutputSizeMismatch;

    br.alignToByte();
    if (br.input.len - br.pos < 4) return error.TruncatedInput;
    const expected_adler = readIntFast(u32, br.input[br.pos..][0..4], .big);
    br.pos += 4;
    if (adler32(output[0..out_pos]) != expected_adler) return error.InvalidChecksum;
    return .{ .consumed = br.pos, .written = out_pos };
}

/// Inflates up to `output.len` prefix bytes of a zlib-framed stream and stops early once `output`
/// is full (or the stream ends). Skips Adler-32 verification; intended only for read-only metadata
/// peeks that fall back to full `inflateExact` when the prefix is insufficient.
pub fn inflatePrefix(input: []const u8, output: []u8) InflateError!usize {
    if (input.len < 2) return error.TruncatedInput;
    const cmf = input[0];
    const flg = input[1];
    if ((cmf & 0x0f) != 8 or (cmf >> 4) > 7) return error.BadZlibHeader;
    if ((@as(u16, cmf) * 256 + @as(u16, flg)) % 31 != 0) return error.BadZlibHeader;
    if ((flg & 0x20) != 0) return error.BadZlibHeader;
    if (output.len == 0) return 0;

    var br = BitReader.init(input, 2);
    var out_pos: usize = 0;

    var bfinal: u32 = 0;
    for (0..input.len) |_| {
        bfinal = try br.takeBits(1);
        const btype = try br.takeBits(2);
        switch (btype) {
            0 => {
                br.alignToByte();
                if (br.input.len - br.pos < 4) return error.TruncatedInput;
                const len = readIntFast(u16, br.input[br.pos..][0..2], .little);
                const nlen = readIntFast(u16, br.input[br.pos + 2 ..][0..2], .little);
                if (len != ~nlen) return error.InvalidBlockType;
                br.pos += 4;
                const copy_len = @min(@as(usize, len), output.len - out_pos);
                if (br.input.len - br.pos < copy_len) return error.TruncatedInput;
                copyBytes(output[out_pos..][0..copy_len], br.input[br.pos..][0..copy_len]);
                br.pos += copy_len;
                out_pos += copy_len;
                if (out_pos >= output.len) return out_pos;
            },
            1 => {
                try decodeHuffmanBlock(FixedLitTable, FixedDstTable, true, &br, &fixed_lit_table, &fixed_dst_table, output, &out_pos);
                if (out_pos >= output.len) return out_pos;
            },
            2 => {
                try decodeDynamicBlock(true, &br, output, &out_pos);
                if (out_pos >= output.len) return out_pos;
            },
            else => return error.InvalidBlockType,
        }
        if (bfinal != 0) break;
    }
    return out_pos;
}

fn testCompressZlib(allocator: std.mem.Allocator, payload: []const u8, options: std.compress.flate.Compress.Options) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try out.ensureUnusedCapacity(64);
    var window_buf: [std.compress.flate.max_window_len]u8 = undefined;
    var compressor = try std.compress.flate.Compress.init(&out.writer, &window_buf, .zlib, options);
    try compressor.writer.writeAll(payload);
    try compressor.finish();
    return out.toOwnedSlice();
}

test "inflateExact decodes stored, fixed, and dynamic blocks with exact consumed length" {
    const allocator = std.testing.allocator;

    // 1. Empty payload (stored & fixed)
    {
        const empty_stored = [_]u8{ 0x78, 0x01, 0x01, 0x00, 0x00, 0xff, 0xff, 0x00, 0x00, 0x00, 0x01, 0xde, 0xad };
        var out: [0]u8 = .{};
        const consumed = try inflateExact(&empty_stored, &out);
        try std.testing.expectEqual(@as(usize, 11), consumed);
    }

    // 2. Stored block with trailing bytes
    {
        const msg = "hello stored zlib";
        var stream: std.ArrayList(u8) = .empty;
        defer stream.deinit(allocator);
        try stream.appendSlice(allocator, &.{ 0x78, 0x01, 0x01 });
        const len_u16: u16 = msg.len;
        try stream.appendSlice(allocator, &std.mem.toBytes(std.mem.nativeToLittle(u16, len_u16)));
        try stream.appendSlice(allocator, &std.mem.toBytes(std.mem.nativeToLittle(u16, ~len_u16)));
        try stream.appendSlice(allocator, msg);
        const chk = adler32(msg);
        try stream.appendSlice(allocator, &std.mem.toBytes(std.mem.nativeToBig(u32, chk)));
        const expected_consumed = stream.items.len;
        try stream.appendSlice(allocator, "TRAILING");

        var out: [msg.len]u8 = undefined;
        const consumed = try inflateExact(stream.items, &out);
        try std.testing.expectEqual(expected_consumed, consumed);
        try std.testing.expectEqualStrings(msg, &out);
    }

    // 3. Fixed Huffman block (short payload)
    {
        const payload = "commit 123\x00tree 0123456789abcdef\n";
        const compressed = try testCompressZlib(allocator, payload, .level_4);
        defer allocator.free(compressed);
        var with_trailer = try allocator.alloc(u8, compressed.len + 5);
        defer allocator.free(with_trailer);
        @memcpy(with_trailer[0..compressed.len], compressed);
        @memcpy(with_trailer[compressed.len..], "EXTRA");

        var out: [payload.len]u8 = undefined;
        const consumed = try inflateExact(with_trailer, &out);
        try std.testing.expectEqual(compressed.len, consumed);
        try std.testing.expectEqualStrings(payload, &out);
    }

    // 4. Dynamic Huffman + LZ77 overlapping matches (dist == 1, dist < len, dist >= len)
    {
        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(allocator);
        // dist == 1 run
        for (0..300) |_| try payload.append(allocator, 'A');
        // dist == 3 overlapping pattern
        for (0..200) |_| try payload.appendSlice(allocator, "xyz");
        // varied distribution to trigger dynamic Huffman with deep codes
        for (0..4096) |i| {
            const b: u8 = @truncate((i *% 31 +% 7) ^ (i >> 5));
            try payload.append(allocator, b);
        }
        // non-overlapping match (dist >= len)
        try payload.appendSlice(allocator, payload.items[0..500]);

        const compressed = try testCompressZlib(allocator, payload.items, .level_6);
        defer allocator.free(compressed);
        const out = try allocator.alloc(u8, payload.items.len);
        defer allocator.free(out);
        const consumed = try inflateExact(compressed, out);
        try std.testing.expectEqual(compressed.len, consumed);
        try std.testing.expectEqualSlices(u8, payload.items, out);
    }

    // 5. Multi-block stream (stored + fixed)
    {
        const part1 = "first";
        const part2 = "second";
        const full = part1 ++ part2;
        var stream: std.ArrayList(u8) = .empty;
        defer stream.deinit(allocator);
        // Zlib header
        try stream.appendSlice(allocator, &.{ 0x78, 0x01 });
        // Non-final stored block: part1
        try stream.append(allocator, 0x00);
        const l1: u16 = part1.len;
        try stream.appendSlice(allocator, &std.mem.toBytes(std.mem.nativeToLittle(u16, l1)));
        try stream.appendSlice(allocator, &std.mem.toBytes(std.mem.nativeToLittle(u16, ~l1)));
        try stream.appendSlice(allocator, part1);
        // Final stored block: part2
        try stream.append(allocator, 0x01);
        const l2: u16 = part2.len;
        try stream.appendSlice(allocator, &std.mem.toBytes(std.mem.nativeToLittle(u16, l2)));
        try stream.appendSlice(allocator, &std.mem.toBytes(std.mem.nativeToLittle(u16, ~l2)));
        try stream.appendSlice(allocator, part2);
        // Adler-32
        const chk = adler32(full);
        try stream.appendSlice(allocator, &std.mem.toBytes(std.mem.nativeToBig(u32, chk)));

        var out: [full.len]u8 = undefined;
        const consumed = try inflateExact(stream.items, &out);
        try std.testing.expectEqual(stream.items.len, consumed);
        try std.testing.expectEqualStrings(full, &out);
    }
}

test "bounded inflate verifies only written bytes and rejects overflow" {
    const payload: [2048]u8 = @splat(42);
    const compressed = try testCompressZlib(std.testing.allocator, &payload, .level_6);
    defer std.testing.allocator.free(compressed);
    var output: [payload.len + 64]u8 = undefined;
    const written = try inflateBounded(compressed, &output);
    try std.testing.expectEqualSlices(u8, &payload, output[0..written]);
    try std.testing.expectError(error.OutputTooLarge, inflateBounded(compressed, output[0 .. payload.len - 1]));
    try std.testing.expectError(error.OutputSizeMismatch, inflateExact(compressed, &output));
    if (compressed.len == 0) return error.TestUnexpectedResult;
    compressed[compressed.len - 1] ^= 1;
    try std.testing.expectError(error.InvalidChecksum, inflateBounded(compressed, &output));
}

test "inflateExact rejects malformed zlib streams" {
    var out: [16]u8 = undefined;

    // Truncated header
    try std.testing.expectError(error.TruncatedInput, inflateExact(&.{0x78}, &out));
    // Bad CMF (not deflate)
    try std.testing.expectError(error.BadZlibHeader, inflateExact(&.{ 0x79, 0x01 }, &out));
    // Bad FCHECK
    try std.testing.expectError(error.BadZlibHeader, inflateExact(&.{ 0x78, 0x00 }, &out));
    // FDICT set (0x78, 0x3b -> (0x78*256 + 0x3b) = 30779, 30779 % 31 = 27; use 0x78, 0xbb -> 30907 % 31 == 0)
    try std.testing.expectError(error.BadZlibHeader, inflateExact(&.{ 0x78, 0xbb }, &out));
    // Invalid block type 3 (bfinal=1, btype=3 -> 0b111 = 0x07)
    try std.testing.expectError(error.InvalidBlockType, inflateExact(&.{ 0x78, 0x01, 0x07, 0, 0, 0, 0 }, &out));
    // Wrong Adler-32 checksum on empty stream
    var empty: [0]u8 = .{};
    try std.testing.expectError(error.InvalidChecksum, inflateExact(&.{ 0x78, 0x01, 0x01, 0x00, 0x00, 0xff, 0xff, 0x00, 0x00, 0x00, 0x02 }, &empty));
    // Output size mismatch (stream produces 0 bytes, buffer expects 16)
    try std.testing.expectError(error.OutputSizeMismatch, inflateExact(&.{ 0x78, 0x01, 0x01, 0x00, 0x00, 0xff, 0xff, 0x00, 0x00, 0x00, 0x01 }, &out));
    // Output too large (stream produces 3 bytes, buffer expects 2)
    var small: [2]u8 = undefined;
    try std.testing.expectError(error.OutputTooLarge, inflateExact(&.{ 0x78, 0x01, 0x01, 0x03, 0x00, 0xfc, 0xff, 'a', 'b', 'c', 0, 0, 0, 0 }, &small));
    // Truncated stored block
    try std.testing.expectError(error.TruncatedInput, inflateExact(&.{ 0x78, 0x01, 0x01, 0x05, 0x00, 0xfa, 0xff, 'a', 'b' }, &out));
    // Invalid distance > out_pos in fixed Huffman block:
    // bfinal=1 (1), btype=1 (01), sym 257 (7-bit MSB-first 0000001 -> bits 3..9 = 0,0,0,0,0,0,1), dist 0 (00000)
    // byte 0 = 0b0000_0011 = 0x03, byte 1 = 0b0000_0010 = 0x02
    try std.testing.expectError(error.InvalidDistance, inflateExact(&.{ 0x78, 0x01, 0x03, 0x02, 0x00, 0x00, 0x00, 0x00 }, &out));
}

test "adler32Update matches scalar reference on worst-case 0xff and boundary lengths" {
    const allocator = std.testing.allocator;
    const max_len: usize = 6000;
    const all_ff = try allocator.alloc(u8, max_len);
    defer allocator.free(all_ff);
    @memset(all_ff, 0xff);

    const lens = [_]usize{ 0, 1, 15, 16, 17, 255, 256, 257, 512, 5375, 5376, 5377, 6000 };
    for (lens) |n| {
        var ref_a: u32 = 1;
        var ref_b: u32 = 0;
        for (all_ff[0..n]) |byte| {
            ref_a = (ref_a + byte) % 65521;
            ref_b = (ref_b + ref_a) % 65521;
        }
        const expected = (ref_b << 16) | ref_a;
        try std.testing.expectEqual(expected, adler32(all_ff[0..n]));
    }
}

test "inflatePrefix decodes exact prefix of stored, fixed, and dynamic streams" {
    const allocator = std.testing.allocator;
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(allocator);
    try payload.appendSlice(allocator, "object 0123456789abcdef0123456789abcdef01234567\ntype commit\ntag v6.0\ntagger Linus Torvalds <torvalds@linux-foundation.org> 1664744943 -0700\n\nLinux 6.0\n");
    for (0..2048) |i| {
        const b: u8 = @truncate((i *% 29 +% 13) ^ (i >> 4));
        try payload.append(allocator, b);
    }
    const compressed = try testCompressZlib(allocator, payload.items, .level_6);
    defer allocator.free(compressed);

    var prefix_64: [64]u8 = undefined;
    const got_64 = try inflatePrefix(compressed, &prefix_64);
    try std.testing.expectEqual(@as(usize, 64), got_64);
    try std.testing.expectEqualSlices(u8, payload.items[0..64], &prefix_64);

    var prefix_256: [256]u8 = undefined;
    const got_256 = try inflatePrefix(compressed, &prefix_256);
    try std.testing.expectEqual(@as(usize, 256), got_256);
    try std.testing.expectEqualSlices(u8, payload.items[0..256], &prefix_256);

    var prefix_full = try allocator.alloc(u8, payload.items.len + 32);
    defer allocator.free(prefix_full);
    const got_full = try inflatePrefix(compressed, prefix_full);
    try std.testing.expectEqual(payload.items.len, got_full);
    try std.testing.expectEqualSlices(u8, payload.items, prefix_full[0..got_full]);
}
