// SPDX-License-Identifier: GPL-3.0-only
//! Bounded Git pack v2/v3 reader with fanout-indexed lookup and cached pack handles.
const std = @import("std");
const builtin = @import("builtin");
const objects = @import("objects.zig");
const sha1 = @import("sha1.zig");
const zlib = @import("zlib.zig");

inline fn readIntFast(comptime T: type, bytes: *const [@sizeOf(T)]u8, comptime endian: std.builtin.Endian) T {
    const vec: @Vector(@sizeOf(T), u8) = bytes.*;
    const v: T = @bitCast(vec);
    return if (builtin.cpu.arch.endian() == endian) v else @byteSwap(v);
}

inline fn orderOid(a: *const [20]u8, b: *const [20]u8) std.math.Order {
    const a0 = readIntFast(u64, a[0..8], .big);
    const b0 = readIntFast(u64, b[0..8], .big);
    if (a0 != b0) return if (a0 < b0) .lt else .gt;
    const a1 = readIntFast(u64, a[8..16], .big);
    const b1 = readIntFast(u64, b[8..16], .big);
    if (a1 != b1) return if (a1 < b1) .lt else .gt;
    const a2 = readIntFast(u32, a[16..20], .big);
    const b2 = readIntFast(u32, b[16..20], .big);
    if (a2 != b2) return if (a2 < b2) .lt else .gt;
    return .eq;
}

pub const max_pack_bytes: usize = 64 * 1024 * 1024;
pub const max_pack_objects: usize = 1000000;
pub const max_local_pack_bytes: u64 = 16 * 1024 * 1024 * 1024;
pub const max_local_pack_objects: usize = 32_000_000;
const inline_index_max_bytes: u64 = 64 * 1024;
const max_total_inline_index_bytes: u64 = 256 * 1024;
const idx_search_buf_entries: usize = 400;
pub const max_packs: usize = 1024;
const max_delta_depth: usize = 64;
const obj_cache_slots: usize = 1024;
const max_obj_cache_bytes: usize = 2 * 1024 * 1024;
const max_cached_obj_bytes: usize = 256 * 1024;
const large_pack_threshold_bytes: u64 = 32 * 1024 * 1024;
const small_pack_window_bytes: usize = 32 * 1024;
const large_pack_window_bytes: usize = 8 * 1024;
const gc_pack_read_ahead_bytes: usize = 256 * 1024;
const gc_max_inline_pack_bytes: usize = 8 * 1024 * 1024;
const pack_win_slots: usize = 16;
const pack_win_nearby_bytes: u64 = 64 * 1024;
const idx_page_size: usize = 4096;
const idx_page_slots: usize = 512;
const idx_page_cache_bytes: usize = idx_page_size * idx_page_slots;
const max_compressed_scratch_bytes: usize = 2 * 1024 * 1024;
pub const Object = struct { kind: objects.Kind, data: []u8 };
pub const FoundObject = struct {
    kind: objects.Kind,
    data: []u8,
    verified: bool,
    pack_index: usize,
    offset: u64,
};

const ObjSlot = struct {
    valid: bool = false,
    pack_index: usize = 0,
    offset: u64 = 0,
    kind: objects.Kind = .blob,
    data: []u8 = &.{},
    verified_oid: ?objects.Oid = null,
};

const IdxPageTag = struct {
    valid: bool = false,
    pack_index: usize = 0,
    page_offset: u64 = 0,
    page_len: usize = 0,
};

const PackWindow = struct {
    buf: ?[]u8 = null,
    valid: bool = false,
    pack_index: usize = 0,
    start: u64 = 0,
    len: usize = 0,
    last_used: u64 = 0,
};

const DecodedEntry = struct {
    kind: u8,
    base_offset: ?u64,
    payload: []u8,
};

const IndexLayout = struct {
    count: usize,
    names_start: u64,
    offset_start: u64,
    offsets_end: u64,
};

const OpenedIndex = struct {
    index: ?[]u8,
    idx_mmap: ?std.Io.File.MemoryMap = null,
    idx_file: ?std.Io.File,
    idx_len: u64,
    fanout: [256]u32,
    layout: IndexLayout,
};

const max_idx_mmap_bytes: u64 = if (@sizeOf(usize) >= 8) 64 * 1024 * 1024 else 0;

const OpenedPack = struct {
    file: std.Io.File,
    pack_len: u64,
};

fn readBe(bytes: []const u8, offset: usize) !u32 {
    if (offset > bytes.len or bytes.len - offset < 4) return error.TruncatedPack;
    return readIntFast(u32, bytes[offset..][0..4], .big);
}

fn parseIndexHeader(header: *const [1032]u8, idx_len: u64, fanout_out: ?*[256]u32) !IndexLayout {
    if (idx_len < 1072 or try readBe(header, 0) != 0xff744f63 or try readBe(header, 4) != 2) {
        return error.InvalidIndex;
    }
    var prev: u32 = 0;
    for (0..256) |i| {
        const value = try readBe(header, 8 + i * 4);
        if (value < prev) return error.InvalidIndex;
        prev = value;
        if (fanout_out) |fanout| fanout[i] = value;
    }
    const count_u32 = prev;
    if (count_u32 > max_local_pack_objects) return error.TooManyObjects;
    const count: usize = count_u32;
    const count_u64: u64 = count_u32;
    const names_start: u64 = 1032;
    const name_bytes = try std.math.mul(u64, count_u64, 20);
    const offset_start = try std.math.add(u64, names_start, try std.math.mul(u64, count_u64, 24));
    const offsets_end = try std.math.add(u64, offset_start, try std.math.mul(u64, count_u64, 4));
    if (offsets_end > idx_len - 40 or name_bytes > idx_len - names_start) return error.InvalidIndex;
    return .{
        .count = count,
        .names_start = names_start,
        .offset_start = offset_start,
        .offsets_end = offsets_end,
    };
}

fn parseIndexLayout(index: []const u8) !IndexLayout {
    if (index.len < 1072) return error.InvalidIndex;
    return parseIndexHeader(index[0..1032], index.len, null);
}

fn openIndex(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    name: []const u8,
    inline_threshold: u64,
    allow_mmap: bool,
) !OpenedIndex {
    const idx_file = try dir.openFile(io, name, .{});
    const stat = idx_file.stat(io) catch |err| {
        idx_file.close(io);
        return err;
    };
    const idx_len = stat.size;
    if (idx_len < 1072 or idx_len > max_local_pack_bytes) {
        idx_file.close(io);
        return error.InvalidIndex;
    }
    var header: [1032]u8 = undefined;
    const header_read = idx_file.readPositionalAll(io, &header, 0) catch |err| {
        idx_file.close(io);
        return err;
    };
    if (header_read != header.len) {
        idx_file.close(io);
        return error.InvalidIndex;
    }
    var fanout: [256]u32 = undefined;
    const layout = parseIndexHeader(&header, idx_len, &fanout) catch |err| {
        idx_file.close(io);
        return err;
    };
    if (idx_len <= inline_threshold) {
        defer idx_file.close(io);
        const len_usize = std.math.cast(usize, idx_len) orelse return error.Overflow;
        const buf = try allocator.alloc(u8, len_usize);
        errdefer allocator.free(buf);
        const got = try idx_file.readPositionalAll(io, buf, 0);
        if (got != len_usize) return error.InvalidIndex;
        return .{
            .index = buf,
            .idx_mmap = null,
            .idx_file = null,
            .idx_len = idx_len,
            .fanout = fanout,
            .layout = layout,
        };
    }
    if (allow_mmap and max_idx_mmap_bytes > 0 and idx_len <= max_idx_mmap_bytes) {
        if (std.math.cast(usize, idx_len)) |len_usize| {
            if (idx_file.createMemoryMap(io, .{
                .len = len_usize,
                .protection = .{ .read = true, .write = false },
                .populate = false,
            })) |mm| {
                return finishMmapIndex(io, idx_file, mm, idx_len, fanout, layout);
            } else |_| {}
        }
    }
    return .{
        .index = null,
        .idx_mmap = null,
        .idx_file = idx_file,
        .idx_len = idx_len,
        .fanout = fanout,
        .layout = layout,
    };
}

fn finishMmapIndex(
    io: std.Io,
    file: std.Io.File,
    mm: std.Io.File.MemoryMap,
    idx_len: u64,
    fanout: [256]u32,
    layout: IndexLayout,
) OpenedIndex {
    if (@import("builtin").os.tag == .linux) {
        _ = std.os.linux.madvise(mm.memory.ptr, mm.memory.len, std.os.linux.MADV.RANDOM);
    }
    file.close(io);
    return .{
        .index = null,
        .idx_mmap = mm,
        .idx_file = null,
        .idx_len = idx_len,
        .fanout = fanout,
        .layout = layout,
    };
}

fn validatePackHeader(header: []const u8, pack_len: u64) !void {
    if (header.len < 12 or pack_len < 32 or pack_len > max_local_pack_bytes) return error.InvalidPack;
    if (!std.mem.eql(u8, header[0..4], "PACK")) return error.InvalidPack;
    const version = try readBe(header, 4);
    if (version != 2 and version != 3) return error.InvalidPack;
    if (try readBe(header, 8) > max_local_pack_objects) return error.TooManyObjects;
}

fn openValidatedPack(io: std.Io, dir: std.Io.Dir, name: []const u8) !OpenedPack {
    const file = try dir.openFile(io, name, .{});
    errdefer file.close(io);
    const stat = try file.stat(io);
    if (stat.size < 32 or stat.size > max_local_pack_bytes) return error.InvalidPack;
    var header: [12]u8 = undefined;
    var read_buf: [64]u8 = undefined;
    var reader = file.reader(io, &read_buf);
    reader.interface.readSliceAll(&header) catch |err| switch (err) {
        error.EndOfStream => return error.InvalidPack,
        else => return err,
    };
    try validatePackHeader(&header, stat.size);
    return .{ .file = file, .pack_len = stat.size };
}

pub fn verifyIndexChecksum(index: []const u8) !void {
    _ = try parseIndexLayout(index);
    const digest = sha1.Sha1.hash(index[0 .. index.len - 20]);
    if (!std.mem.eql(u8, &digest, index[index.len - 20 ..])) return error.InvalidIndexChecksum;
}

fn verifyIndexFileChecksum(io: std.Io, file: std.Io.File, idx_len: u64) !void {
    if (idx_len < 1072) return error.InvalidIndex;
    var read_buf: [16384]u8 = undefined;
    var reader = file.reader(io, &read_buf);
    try reader.seekTo(0);
    var sha = sha1.Sha1.init();
    var remaining: u64 = idx_len - 20;
    while (remaining > 0) {
        var chunk: [16384]u8 = undefined;
        const want = std.math.cast(usize, @min(remaining, chunk.len)) orelse return error.Overflow;
        reader.interface.readSliceAll(chunk[0..want]) catch |err| switch (err) {
            error.EndOfStream => return error.InvalidIndex,
            else => return err,
        };
        sha.update(chunk[0..want]);
        remaining -= want;
    }
    var expected: objects.Oid = undefined;
    reader.interface.readSliceAll(&expected) catch |err| switch (err) {
        error.EndOfStream => return error.InvalidIndex,
        else => return err,
    };
    const actual = sha.finalResult();
    if (!std.mem.eql(u8, &actual, &expected)) return error.InvalidIndexChecksum;
}

fn entryOffsetFromSlice(index: []const u8, layout: IndexLayout, entry_index: usize) !u64 {
    const pos_u64 = try std.math.add(u64, layout.offset_start, try std.math.mul(u64, entry_index, 4));
    const pos = std.math.cast(usize, pos_u64) orelse return error.Overflow;
    const value = try readBe(index, pos);
    if ((value & 0x80000000) == 0) return value;
    const large_index: u64 = value & 0x7fffffff;
    const large_pos_u64 = try std.math.add(u64, layout.offsets_end, try std.math.mul(u64, large_index, 8));
    if (large_pos_u64 > index.len - 40 or index.len - 40 - large_pos_u64 < 8) return error.InvalidIndex;
    const large_pos = std.math.cast(usize, large_pos_u64) orelse return error.Overflow;
    return readIntFast(u64, index[large_pos..][0..8], .big);
}

fn idxPageSlot(pack_index: usize, page_offset: u64) usize {
    const page_shift = comptime std.math.log2_int(usize, idx_page_size);
    const page_num: usize = @truncate(page_offset >> page_shift);
    return ((pack_index *% 17) ^ page_num) & (idx_page_slots - 1);
}

fn readIdxCached(
    cache: ?*Cache,
    allocator: ?std.mem.Allocator,
    io: std.Io,
    pack_index: usize,
    entry: *const Cache.Entry,
    offset: u64,
    out_buf: []u8,
) !void {
    const idx_file = entry.idx_file orelse return error.InvalidIndex;
    if (out_buf.len == 0) return;
    if (offset > entry.idx_len or entry.idx_len - offset < out_buf.len) return error.InvalidIndex;
    const c = cache orelse {
        if (try idx_file.readPositionalAll(io, out_buf, offset) != out_buf.len) return error.InvalidIndex;
        return;
    };
    const alloc = allocator orelse {
        if (try idx_file.readPositionalAll(io, out_buf, offset) != out_buf.len) return error.InvalidIndex;
        return;
    };
    const pages = c.idx_pages orelse blk: {
        const buf = try alloc.alloc(u8, idx_page_cache_bytes);
        errdefer alloc.free(buf);
        const tags = try alloc.alloc(IdxPageTag, idx_page_slots);
        @memset(tags, .{});
        c.idx_pages = buf;
        c.idx_page_tags = tags;
        break :blk buf;
    };
    const page_tags = c.idx_page_tags orelse return error.InvalidIndex;
    var done: usize = 0;
    var cur_off: u64 = offset;
    while (done < out_buf.len) {
        const page_off: u64 = cur_off & ~@as(u64, idx_page_size - 1);
        const in_page = std.math.cast(usize, cur_off - page_off) orelse return error.Overflow;
        const slot_idx = idxPageSlot(pack_index, page_off);
        const tag = &page_tags[slot_idx];
        const page_slice = pages[slot_idx * idx_page_size ..][0..idx_page_size];
        if (!tag.valid or tag.pack_index != pack_index or tag.page_offset != page_off) {
            const got = try idx_file.readPositionalAll(io, page_slice, page_off);
            tag.* = .{
                .valid = true,
                .pack_index = pack_index,
                .page_offset = page_off,
                .page_len = got,
            };
        }
        if (in_page >= tag.page_len) return error.InvalidIndex;
        const avail = tag.page_len - in_page;
        const take = @min(out_buf.len - done, avail);
        objects.copyBytes(out_buf[done..][0..take], page_slice[in_page..][0..take]);
        done += take;
        cur_off += take;
    }
}

fn entryOffsetInEntry(
    cache: ?*Cache,
    allocator: ?std.mem.Allocator,
    io: std.Io,
    pack_index: usize,
    entry: *const Cache.Entry,
    entry_index: usize,
) !u64 {
    if (entry.indexSlice()) |index| {
        return entryOffsetFromSlice(index, entry.layout, entry_index);
    }
    const pos = try std.math.add(u64, entry.layout.offset_start, try std.math.mul(u64, entry_index, 4));
    if (pos > entry.idx_len - 40 or entry.idx_len - 40 - pos < 4) return error.InvalidIndex;
    var raw4: [4]u8 = undefined;
    try readIdxCached(cache, allocator, io, pack_index, entry, pos, &raw4);
    const value = readIntFast(u32, &raw4, .big);
    if ((value & 0x80000000) == 0) return value;
    const large_index: u64 = value & 0x7fffffff;
    const large_pos = try std.math.add(u64, entry.layout.offsets_end, try std.math.mul(u64, large_index, 8));
    if (large_pos > entry.idx_len - 40 or entry.idx_len - 40 - large_pos < 8) return error.InvalidIndex;
    var raw8: [8]u8 = undefined;
    try readIdxCached(cache, allocator, io, pack_index, entry, large_pos, &raw8);
    return readIntFast(u64, &raw8, .big);
}

pub fn lookupOffset(index: []const u8, oid: objects.Oid) !?u64 {
    const layout = try parseIndexLayout(index);
    const bucket: usize = oid[0];
    var low: usize = if (bucket == 0) 0 else try readBe(index, 8 + (bucket - 1) * 4);
    var high: usize = try readBe(index, 8 + bucket * 4);
    if (low > high or high > layout.count) return error.InvalidIndex;
    const names_start = std.math.cast(usize, layout.names_start) orelse return error.Overflow;
    while (low < high) {
        const mid = low + (high - low) / 2;
        const position = names_start + mid * 20;
        switch (orderOid(index[position..][0..20], &oid)) {
            .lt => low = mid + 1,
            .gt => high = mid,
            .eq => return try entryOffsetFromSlice(index, layout, mid),
        }
    }
    return null;
}

pub fn indexOffset(index: []const u8, oid: objects.Oid) !?u64 {
    return lookupOffset(index, oid);
}

fn lookupOffsetInEntry(
    cache: ?*Cache,
    allocator: ?std.mem.Allocator,
    io: std.Io,
    pack_index: usize,
    entry: *const Cache.Entry,
    oid: objects.Oid,
) !?u64 {
    const bucket: usize = oid[0];
    var low: usize = if (bucket == 0) 0 else entry.fanout[bucket - 1];
    var high: usize = entry.fanout[bucket];
    if (low > high or high > entry.layout.count) return error.InvalidIndex;
    if (entry.indexSlice()) |index| {
        const names_start = std.math.cast(usize, entry.layout.names_start) orelse return error.Overflow;
        if (high - low > 16) {
            const span: u64 = high - low;
            const key: u64 = readIntFast(u32, oid[1..5], .big);
            const prod = try std.math.mul(u64, span, key);
            const rel_est = std.math.cast(usize, prod >> 32) orelse 0;
            const est = @min(low + rel_est, high - 1);
            const est_pos = names_start + est * 20;
            switch (orderOid(index[est_pos..][0..20], &oid)) {
                .eq => return try entryOffsetFromSlice(index, entry.layout, est),
                .lt => {
                    low = est + 1;
                    if (high - low > 32) {
                        const near = @min(low + 64, high - 1);
                        const near_pos = names_start + near * 20;
                        switch (orderOid(index[near_pos..][0..20], &oid)) {
                            .eq => return try entryOffsetFromSlice(index, entry.layout, near),
                            .gt => high = near,
                            .lt => low = near + 1,
                        }
                    }
                },
                .gt => {
                    high = est;
                    if (high - low > 32) {
                        const near = if (high - low > 64) high - 64 else low;
                        const near_pos = names_start + near * 20;
                        switch (orderOid(index[near_pos..][0..20], &oid)) {
                            .eq => return try entryOffsetFromSlice(index, entry.layout, near),
                            .lt => low = near + 1,
                            .gt => high = near,
                        }
                    }
                },
            }
        }
        while (low < high) {
            const mid = low + (high - low) / 2;
            const position = names_start + mid * 20;
            switch (orderOid(index[position..][0..20], &oid)) {
                .lt => low = mid + 1,
                .gt => high = mid,
                .eq => return try entryOffsetFromSlice(index, entry.layout, mid),
            }
        }
        return null;
    }
    if (high - low > 16) {
        const span: u64 = high - low;
        const key: u64 = readIntFast(u32, oid[1..5], .big);
        const prod = try std.math.mul(u64, span, key);
        const rel_est = std.math.cast(usize, prod >> 32) orelse 0;
        const est = @min(low + rel_est, high - 1);
        const est_pos = try std.math.add(u64, entry.layout.names_start, try std.math.mul(u64, est, 20));
        var cand: objects.Oid = undefined;
        try readIdxCached(cache, allocator, io, pack_index, entry, est_pos, &cand);
        const page_off: u64 = est_pos & ~@as(u64, idx_page_size - 1);
        switch (orderOid(&cand, &oid)) {
            .eq => return try entryOffsetInEntry(cache, allocator, io, pack_index, entry, est),
            .lt => {
                low = est + 1;
                if (low < high) {
                    const page_end = page_off + idx_page_size;
                    var narrowed = false;
                    if (page_end >= entry.layout.names_start + 20) {
                        const page_last = std.math.cast(usize, (page_end - 20 - entry.layout.names_start) / 20) orelse (high - 1);
                        const last_in_page = @min(page_last, high - 1);
                        if (last_in_page >= low) {
                            const last_pos = try std.math.add(u64, entry.layout.names_start, try std.math.mul(u64, last_in_page, 20));
                            var page_cand: objects.Oid = undefined;
                            try readIdxCached(cache, allocator, io, pack_index, entry, last_pos, &page_cand);
                            switch (orderOid(&page_cand, &oid)) {
                                .eq => return try entryOffsetInEntry(cache, allocator, io, pack_index, entry, last_in_page),
                                .gt => {
                                    high = last_in_page;
                                    narrowed = true;
                                },
                                .lt => low = last_in_page + 1,
                            }
                        }
                    }
                    if (!narrowed and low < high) {
                        const near_hi = @min(low + 200, high - 1);
                        const near_pos = try std.math.add(u64, entry.layout.names_start, try std.math.mul(u64, near_hi, 20));
                        var near_cand: objects.Oid = undefined;
                        try readIdxCached(cache, allocator, io, pack_index, entry, near_pos, &near_cand);
                        switch (orderOid(&near_cand, &oid)) {
                            .eq => return try entryOffsetInEntry(cache, allocator, io, pack_index, entry, near_hi),
                            .gt => high = near_hi,
                            .lt => low = near_hi + 1,
                        }
                    }
                }
            },
            .gt => {
                high = est;
                if (low < high) {
                    var narrowed = false;
                    const page_first: usize = if (page_off > entry.layout.names_start)
                        std.math.cast(usize, (page_off - entry.layout.names_start + 19) / 20) orelse low
                    else
                        low;
                    const first_in_page = @max(page_first, low);
                    if (first_in_page < high) {
                        const first_pos = try std.math.add(u64, entry.layout.names_start, try std.math.mul(u64, first_in_page, 20));
                        var page_cand: objects.Oid = undefined;
                        try readIdxCached(cache, allocator, io, pack_index, entry, first_pos, &page_cand);
                        switch (orderOid(&page_cand, &oid)) {
                            .eq => return try entryOffsetInEntry(cache, allocator, io, pack_index, entry, first_in_page),
                            .lt => {
                                low = first_in_page + 1;
                                narrowed = true;
                            },
                            .gt => high = first_in_page,
                        }
                    }
                    if (!narrowed and low < high) {
                        const near_lo = if (high - low > 200) high - 200 else low;
                        const near_pos = try std.math.add(u64, entry.layout.names_start, try std.math.mul(u64, near_lo, 20));
                        var near_cand: objects.Oid = undefined;
                        try readIdxCached(cache, allocator, io, pack_index, entry, near_pos, &near_cand);
                        switch (orderOid(&near_cand, &oid)) {
                            .eq => return try entryOffsetInEntry(cache, allocator, io, pack_index, entry, near_lo),
                            .lt => low = near_lo + 1,
                            .gt => high = near_lo,
                        }
                    }
                }
            },
        }
    }
    while (low < high) {
        const mid = low + (high - low) / 2;
        const pos = try std.math.add(u64, entry.layout.names_start, try std.math.mul(u64, mid, 20));
        var cand: objects.Oid = undefined;
        try readIdxCached(cache, allocator, io, pack_index, entry, pos, &cand);
        switch (orderOid(&cand, &oid)) {
            .lt => low = mid + 1,
            .gt => high = mid,
            .eq => return try entryOffsetInEntry(cache, allocator, io, pack_index, entry, mid),
        }
    }
    return null;
}

fn findPrefixInEntry(
    cache: ?*Cache,
    allocator: ?std.mem.Allocator,
    io: std.Io,
    pack_index: usize,
    entry: *const Cache.Entry,
    bucket: usize,
    min_oid: objects.Oid,
    prefix_hex: []const u8,
    found: *?objects.Oid,
) !void {
    var low: usize = if (bucket == 0) 0 else entry.fanout[bucket - 1];
    const bucket_high: usize = entry.fanout[bucket];
    if (low > bucket_high or bucket_high > entry.layout.count) return error.InvalidIndex;
    var high: usize = bucket_high;
    if (entry.indexSlice()) |index| {
        const names_start = std.math.cast(usize, entry.layout.names_start) orelse return error.Overflow;
        while (low < high) {
            const mid = low + (high - low) / 2;
            const position = names_start + mid * 20;
            if (orderOid(index[position..][0..20], &min_oid) == .lt) {
                low = mid + 1;
            } else {
                high = mid;
            }
        }
        for (low..bucket_high) |i| {
            const position = names_start + i * 20;
            const oid: objects.Oid = index[position..][0..20].*;
            const hex = objects.formatOid(oid);
            if (!std.ascii.eqlIgnoreCase(hex[0..prefix_hex.len], prefix_hex)) break;
            if (found.*) |existing| {
                if (!std.mem.eql(u8, &existing, &oid)) return error.AmbiguousObject;
            } else {
                found.* = oid;
            }
        }
        return;
    }
    while (low < high) {
        const mid = low + (high - low) / 2;
        const pos = try std.math.add(u64, entry.layout.names_start, try std.math.mul(u64, mid, 20));
        var cand: objects.Oid = undefined;
        try readIdxCached(cache, allocator, io, pack_index, entry, pos, &cand);
        if (orderOid(&cand, &min_oid) == .lt) {
            low = mid + 1;
        } else {
            high = mid;
        }
    }
    for (low..bucket_high) |i| {
        const pos = try std.math.add(u64, entry.layout.names_start, try std.math.mul(u64, i, 20));
        var oid: objects.Oid = undefined;
        try readIdxCached(cache, allocator, io, pack_index, entry, pos, &oid);
        const hex = objects.formatOid(oid);
        if (!std.ascii.eqlIgnoreCase(hex[0..prefix_hex.len], prefix_hex)) return;
        if (found.*) |existing| {
            if (!std.mem.eql(u8, &existing, &oid)) return error.AmbiguousObject;
        } else {
            found.* = oid;
        }
    }
}

/// Caller owns the returned slice and frees it with allocator.
pub fn inflateExact(allocator: std.mem.Allocator, reader: *std.Io.Reader, expected_size: usize) ![]u8 {
    if (expected_size > objects.max_object_bytes) return error.ObjectTooLarge;
    if (expected_size == 0) {
        var scratch: [1]u8 = undefined;
        var out = std.Io.Writer.fixed(&scratch);
        const written = reader.streamRemaining(&out) catch |err| switch (err) {
            error.WriteFailed => return error.InvalidPack,
            else => return err,
        };
        if (written != 0) return error.InvalidPack;
        return try allocator.alloc(u8, 0);
    }
    const buf = try allocator.alloc(u8, expected_size);
    errdefer allocator.free(buf);
    var out = std.Io.Writer.fixed(buf);
    const written = reader.streamRemaining(&out) catch |err| switch (err) {
        error.WriteFailed => return error.InvalidPack,
        else => return err,
    };
    if (written != expected_size) return error.InvalidPack;
    return buf;
}

fn objCacheSlot(pack_index: usize, offset: u64) usize {
    const off_mix: usize = @truncate((offset *% 0x85ebca6b) ^ (offset >> 7));
    return ((pack_index *% 0x9e3779b9) ^ off_mix) & (obj_cache_slots - 1);
}

/// A negative membership filter built from complete primary pack indexes.
pub const OidFilter = union(enum) {
    const min_bytes: usize = 128 * 1024;
    const max_bytes: usize = 2 * 1024 * 1024;
    const dense_max_bytes: usize = 4 * 1024 * 1024;
    const dense_min_objects: usize = 2 * 1024 * 1024;
    const max_objects: usize = 4 * 1024 * 1024;
    bits: struct { bytes: []u8, hints: []u16, hits: usize = 0, large_batch: bool = false },
    absent: struct { oids: []objects.Oid, large_batch: bool },

    pub fn deinit(self: OidFilter, allocator: std.mem.Allocator) void {
        switch (self) {
            .bits => |table| {
                allocator.free(table.bytes);
                allocator.free(table.hints);
            },
            .absent => |missing| allocator.free(missing.oids),
        }
    }

    fn bucket(byte_count: usize, prefix: *const [4]u8) usize {
        const key: usize = (@as(usize, prefix[0]) << 16) |
            (@as(usize, prefix[1]) << 8) | prefix[2] |
            ((@as(usize, prefix[3]) & 1) << 24);
        return key & (byte_count * 8 - 1);
    }

    fn insert(bits: []u8, prefix: *const [4]u8) void {
        const bit = bucket(bits.len, prefix);
        bits[bit / 8] |= @as(u8, 1) << @as(u3, @truncate(bit));
    }

    // Each hint stores a ten-bit pack number and a nonzero six-bit tag.
    // Probe at most four adjacent entries even on adversarial input.
    const hint_mask: u16 = max_packs - 1;
    const probe_count: usize = 4;

    fn hintTag(prefix: *const [4]u8) u16 {
        return @as(u16, @max(1, prefix[3] >> 2)) << 10;
    }

    fn recordHint(hints: []u16, prefix: *const [4]u8, pack_index: u10) void {
        const start = bucket(hints.len, prefix) & (hints.len - 1);
        for (0..probe_count) |distance| {
            const slot = &hints[(start + distance) & (hints.len - 1)];
            if (slot.* == 0) {
                slot.* = hintTag(prefix) | @as(u16, pack_index);
                return;
            }
        }
    }

    /// A collision only changes which pack is searched first. Cache.find
    /// still checks the full OID and searches the other packs on a miss.
    pub fn preferredPack(self: OidFilter, oid: *const objects.Oid) ?usize {
        const table = switch (self) {
            .bits => |table| table,
            .absent => return null,
        };
        if (table.hints.len == 0) return null;
        const mask = table.hints.len - 1;
        const start = bucket(table.hints.len, oid[0..4]) & mask;
        const tag = hintTag(oid[0..4]);
        for (0..probe_count) |distance| {
            const hint = table.hints[(start + distance) & mask];
            if (hint == 0) break;
            if (hint & ~hint_mask == tag) return hint & hint_mask;
        }
        return table.hints[start] & hint_mask;
    }

    pub fn mayContain(self: OidFilter, oid: *const objects.Oid) bool {
        switch (self) {
            .bits => |table| {
                const bits = table.bytes;
                const bit = bucket(bits.len, oid[0..4]);
                return (bits[bit / 8] & (@as(u8, 1) << @as(u3, @truncate(bit)))) != 0;
            },
            .absent => |missing| return std.sort.binarySearch(objects.Oid, missing.oids, oid, struct {
                fn order(key: *const objects.Oid, item: objects.Oid) std.math.Order {
                    return orderOid(key, &item);
                }
            }.order) == null,
        }
    }
};

test "GC hint probing wraps and preserves pack zero and the largest pack number" {
    var hints: [8]u16 = @splat(0);
    const filter: OidFilter = .{ .bits = .{ .bytes = &.{}, .hints = &hints } };
    var oid: objects.Oid = @splat(0);
    oid[2] = 7;
    for ([_]u10{ 0, 1023, 17, 35 }, 0..) |pack_index, i| {
        oid[3] = @truncate(i * 8);
        OidFilter.recordHint(&hints, oid[0..4], pack_index);
        try std.testing.expectEqual(@as(?usize, pack_index), filter.preferredPack(&oid));
    }
    oid[3] = 64;
    OidFilter.recordHint(&hints, oid[0..4], 42);
    try std.testing.expectEqual(0, hints[3]);
    try std.testing.expectEqual(@as(?usize, 0), filter.preferredPack(&oid));
}

/// Lazily loaded bounded cache of pack indexes, open pack file handles, decoded objects, and packed-refs.
pub const Cache = struct {
    pub const Entry = struct {
        index: ?[]u8 = null,
        idx_mmap: ?std.Io.File.MemoryMap = null,
        idx_file: ?std.Io.File = null,
        idx_len: u64 = 0,
        fanout: [256]u32,
        layout: IndexLayout,
        pack_name: []u8 = &.{},
        file: ?std.Io.File = null,
        pack_len: u64 = 0,
        last_read_off: u64 = 0,
        has_last_read: bool = false,

        fn indexSlice(self: *const Entry) ?[]const u8 {
            if (self.index) |buf| return buf;
            if (self.idx_mmap) |mm| return mm.memory;
            return null;
        }
    };

    entries: std.ArrayList(Entry),
    pack_dir: ?std.Io.Dir,
    loaded: bool,
    last_hit_pack: usize,
    obj_cache: ?[]ObjSlot,
    cached_bytes: usize,
    idx_pages: ?[]u8,
    idx_page_tags: ?[]IdxPageTag,
    pack_wins: [pack_win_slots]PackWindow,
    pack_win_clock: u64,
    gc_read_ahead: bool = false,
    last_win_slot: usize,
    compressed_scratch: ?[]u8,
    packed_refs: ?[]u8,
    packed_refs_loaded: bool,
    pack_subpath: []const u8 = "objects/pack",

    pub const init: Cache = .{
        .entries = .empty,
        .pack_dir = null,
        .loaded = false,
        .last_hit_pack = 0,
        .obj_cache = null,
        .cached_bytes = 0,
        .idx_pages = null,
        .idx_page_tags = null,
        .pack_wins = @splat(.{}),
        .pack_win_clock = 0,
        .last_win_slot = 0,
        .compressed_scratch = null,
        .packed_refs = null,
        .packed_refs_loaded = false,
        .pack_subpath = "objects/pack",
    };

    fn ensurePackOpen(self: *Cache, io: std.Io, entry: *Entry) !void {
        if (entry.file != null) return;
        const dir = self.pack_dir orelse return error.InvalidPack;
        if (entry.pack_name.len == 0) return error.InvalidPack;
        const opened = try openValidatedPack(io, dir, entry.pack_name);
        entry.file = opened.file;
        entry.pack_len = opened.pack_len;
    }

    fn ensureLoaded(self: *Cache, allocator: std.mem.Allocator, io: std.Io, common: std.Io.Dir) !void {
        if (self.loaded) return;
        errdefer self.invalidate(allocator, io);
        const dir = common.openDir(io, self.pack_subpath, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => {
                self.loaded = true;
                return;
            },
            else => return err,
        };
        self.pack_dir = dir;
        var iterator = dir.iterate();
        var visited: usize = 0;
        var inlined_bytes: u64 = 0;
        while (try iterator.next(io)) |entry| {
            visited += 1;
            if (visited > max_packs) return error.TooManyPacks;
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".idx")) continue;
            if (self.entries.items.len >= max_packs) return error.TooManyPacks;
            const remaining_inline = if (inlined_bytes < max_total_inline_index_bytes)
                @min(inline_index_max_bytes, max_total_inline_index_bytes - inlined_bytes)
            else
                0;
            var opened_idx = try openIndex(allocator, io, dir, entry.name, remaining_inline, true);
            errdefer {
                if (opened_idx.index) |buf| allocator.free(buf);
                if (opened_idx.idx_mmap) |*mm| mm.destroy(io);
                if (opened_idx.idx_file) |f| f.close(io);
            }
            if (opened_idx.index) |buf| {
                inlined_bytes += buf.len;
            }
            const stem = entry.name[0 .. entry.name.len - 4];
            const pack_name = try allocator.alloc(u8, try std.math.add(usize, stem.len, 5));
            errdefer allocator.free(pack_name);
            @memcpy(pack_name[0..stem.len], stem);
            @memcpy(pack_name[stem.len..], ".pack");
            try self.entries.append(allocator, .{
                .index = opened_idx.index,
                .idx_mmap = opened_idx.idx_mmap,
                .idx_file = opened_idx.idx_file,
                .idx_len = opened_idx.idx_len,
                .fanout = opened_idx.fanout,
                .layout = opened_idx.layout,
                .pack_name = pack_name,
            });
        }
        const SortCtx = struct {
            fn greaterThan(_: void, a: Entry, b: Entry) bool {
                return a.layout.count > b.layout.count;
            }
        };
        std.mem.sortUnstable(Entry, self.entries.items, {}, SortCtx.greaterThan);
        self.last_hit_pack = 0;
        self.loaded = true;
    }

    fn lookupObjCache(self: *const Cache, pack_index: usize, offset: u64) ?*const ObjSlot {
        const cache = self.obj_cache orelse return null;
        const slot = &cache[objCacheSlot(pack_index, offset)];
        if (slot.valid and slot.pack_index == pack_index and slot.offset == offset) {
            return slot;
        }
        return null;
    }

    fn evictForSpace(self: *Cache, allocator: std.mem.Allocator, cache: []ObjSlot, target_idx: usize, needed: usize) void {
        const target_len: usize = if (cache[target_idx].valid) cache[target_idx].data.len else 0;
        var i: usize = 1;
        while (i < obj_cache_slots) : (i += 1) {
            if (needed <= max_obj_cache_bytes - (self.cached_bytes - target_len)) return;
            const pos = (target_idx + i) & (obj_cache_slots - 1);
            const s = &cache[pos];
            if (s.valid) {
                self.cached_bytes -= s.data.len;
                allocator.free(s.data);
                s.* = .{};
            }
        }
    }

    fn storeObjCache(
        self: *Cache,
        allocator: std.mem.Allocator,
        pack_index: usize,
        offset: u64,
        kind: objects.Kind,
        data: []const u8,
        verified_oid: ?objects.Oid,
    ) void {
        if (data.len > max_cached_obj_bytes) return;
        const cache = self.obj_cache orelse blk: {
            const buf = allocator.alloc(ObjSlot, obj_cache_slots) catch return;
            @memset(buf, .{});
            self.obj_cache = buf;
            break :blk buf;
        };
        const idx = objCacheSlot(pack_index, offset);
        const slot = &cache[idx];
        if (slot.valid and slot.pack_index == pack_index and slot.offset == offset) {
            if (verified_oid != null) slot.verified_oid = verified_oid;
            return;
        }
        const existing_len: usize = if (slot.valid) slot.data.len else 0;
        if (data.len > max_obj_cache_bytes - (self.cached_bytes - existing_len)) {
            self.evictForSpace(allocator, cache, idx, data.len);
        }
        const existing_after: usize = if (slot.valid) slot.data.len else 0;
        if (data.len > max_obj_cache_bytes - (self.cached_bytes - existing_after)) return;
        const copy = objects.dupeBytes(allocator, data) catch |err| switch (err) {
            error.OutOfMemory => return,
        };
        if (slot.valid) {
            self.cached_bytes -= slot.data.len;
            allocator.free(slot.data);
        }
        slot.* = .{
            .valid = true,
            .pack_index = pack_index,
            .offset = offset,
            .kind = kind,
            .data = copy,
            .verified_oid = verified_oid,
        };
        self.cached_bytes += copy.len;
    }

    pub fn markVerified(self: *Cache, pack_index: usize, offset: u64, oid: objects.Oid) void {
        const cache = self.obj_cache orelse return;
        const slot = &cache[objCacheSlot(pack_index, offset)];
        if (slot.valid and slot.pack_index == pack_index and slot.offset == offset) {
            slot.verified_oid = oid;
        }
    }

    /// Returns a borrowed slice of `packed-refs` owned by Cache, or null if absent.
    pub fn packedRefs(self: *Cache, allocator: std.mem.Allocator, io: std.Io, common: std.Io.Dir) !?[]const u8 {
        if (!self.packed_refs_loaded) {
            const bytes = common.readFileAlloc(io, "packed-refs", allocator, .limited(max_pack_bytes)) catch |err| switch (err) {
                error.FileNotFound => null,
                else => return err,
            };
            self.packed_refs = bytes;
            self.packed_refs_loaded = true;
        }
        return self.packed_refs;
    }

    pub fn invalidatePackedRefs(self: *Cache, allocator: std.mem.Allocator) void {
        if (self.packed_refs) |bytes| {
            allocator.free(bytes);
            self.packed_refs = null;
        }
        self.packed_refs_loaded = false;
    }

    /// Builds a caller-owned negative-only filter when all indexes are cheap to scan.
    /// A positive result still requires an ordinary verified pack lookup.
    pub fn buildOidFilter(self: *Cache, allocator: std.mem.Allocator, io: std.Io, common: std.Io.Dir, small_batch: []const objects.Oid) !?OidFilter {
        const min_filter_packs = 8;
        try self.ensureLoaded(allocator, io, common);
        if (self.entries.items.len == 0) return null;
        const few_packs = self.entries.items.len < min_filter_packs;
        if (few_packs and small_batch.len <= max_exact_filter_batch) {
            return self.buildSmallBatchFilter(allocator, io, small_batch);
        }

        const max_few_pack_objects = 64 * 1024;
        const max_objects = if (few_packs) max_few_pack_objects else OidFilter.max_objects;
        var total: usize = 0;
        for (self.entries.items) |*entry| {
            if (entry.indexSlice() == null or entry.layout.count > max_objects - total) return null;
            total += entry.layout.count;
        }

        const max_bytes = if (total > OidFilter.dense_min_objects) OidFilter.dense_max_bytes else OidFilter.max_bytes;
        const target_bytes = std.math.clamp(total * 16, OidFilter.min_bytes, max_bytes);
        const byte_count = try std.math.ceilPowerOfTwo(usize, target_bytes);
        const bits = try allocator.alloc(u8, byte_count);
        errdefer allocator.free(bits);
        @memset(bits, 0);
        // Use at most 1 MiB for hints when a linear search spans many
        // indexes. Both the filter and hint counts are powers of two.
        const hint_count = if (self.entries.items.len > pack_win_slots and small_batch.len >= 512 and
            total <= 256 * 1024) @min(byte_count / 2, 512 * 1024) else 0;
        const hints = try allocator.alloc(u16, hint_count);
        errdefer allocator.free(hints);
        @memset(hints, 0);
        for (self.entries.items, 0..) |*entry, pack_index| {
            const hint = std.math.cast(u10, pack_index) orelse return error.TooManyPacks;
            const index = entry.indexSlice() orelse return error.InvalidIndex;
            const start = std.math.cast(usize, entry.layout.names_start) orelse return error.InvalidIndex;
            const bytes = try std.math.mul(usize, entry.layout.count, 20);
            if (start > index.len or bytes > index.len - start) return error.InvalidIndex;
            const names = index[start..][0..bytes];
            var offset: usize = 0;
            while (offset < names.len) : (offset += 20) {
                const prefix = names[offset..][0..4];
                OidFilter.insert(bits, prefix);
                if (hints.len != 0) OidFilter.recordHint(hints, prefix, hint);
            }
        }
        var filter: OidFilter = .{ .bits = .{ .bytes = bits, .hints = hints } };
        // Count possible duplicates once. Confirm a sample against the index
        // before using its pack size, since membership bits can collide.
        var first_hit: ?usize = null;
        for (small_batch) |*oid| {
            if (!filter.mayContain(oid)) continue;
            filter.bits.hits += 1;
            if (self.entries.items.len > pack_win_slots or first_hit != null or filter.bits.hits > 8) continue;
            for (self.entries.items, 0..) |*entry, pack_index| {
                const offset = lookupOffsetInEntry(self, allocator, io, pack_index, entry, oid.*) catch continue;
                if (offset != null) {
                    first_hit = pack_index;
                    break;
                }
            }
        }
        filter.bits.large_batch = self.largeVerificationBatch(io, first_hit, filter.bits.hits);
        return filter;
    }

    fn largeVerificationBatch(self: *Cache, io: std.Io, first_hit: ?usize, hits: usize) bool {
        if (hits < 16) return false;
        const entry = &self.entries.items[first_hit orelse return false];
        self.ensurePackOpen(io, entry) catch return false;
        const minimum_mean = std.math.divCeil(u64, gc_max_inline_pack_bytes, hits) catch return false;
        return entry.layout.count != 0 and entry.pack_len / entry.layout.count >= minimum_mean;
    }

    const max_exact_filter_batch: usize = 1024;

    fn buildSmallBatchFilter(self: *Cache, allocator: std.mem.Allocator, io: std.Io, oids: []const objects.Oid) !?OidFilter {
        if (oids.len < 2 or oids.len > max_exact_filter_batch) return null;
        var missing: [max_exact_filter_batch]objects.Oid = @splat(@splat(0));
        var count: usize = 0;
        var first_hit: ?usize = null;
        candidates: for (oids) |oid| {
            for (self.entries.items, 0..) |*entry, pack_index| {
                const offset = lookupOffsetInEntry(self, allocator, io, pack_index, entry, oid) catch continue :candidates;
                if (offset != null) {
                    if (first_hit == null) first_hit = pack_index;
                    continue :candidates;
                }
            }
            missing[count] = oid;
            count += 1;
        }
        // Estimate verification work from possible duplicates only. A few
        // new objects should not serialize a large batch of packed copies.
        const hits = oids.len - count;
        const large_batch = self.largeVerificationBatch(io, first_hit, hits);
        if (count == 0 and !large_batch) return null;
        std.mem.sortUnstable(objects.Oid, missing[0..count], {}, struct {
            fn less(_: void, a: objects.Oid, b: objects.Oid) bool {
                return orderOid(&a, &b) == .lt;
            }
        }.less);
        return .{ .absent = .{
            .oids = try allocator.dupe(objects.Oid, missing[0..count]),
            .large_batch = large_batch,
        } };
    }

    /// Returns caller-owned bytes or null when no cached pack contains oid.
    pub fn find(self: *Cache, allocator: std.mem.Allocator, io: std.Io, common: std.Io.Dir, oid: objects.Oid) !?FoundObject {
        try self.ensureLoaded(allocator, io, common);
        const count = self.entries.items.len;
        if (count == 0) return null;
        const hint = if (self.last_hit_pack < count) self.last_hit_pack else 0;
        if (try lookupOffsetInEntry(self, allocator, io, hint, &self.entries.items[hint], oid)) |offset| {
            return try decodeFromCachedPack(self, allocator, io, hint, offset, oid);
        }
        for (self.entries.items, 0..) |*entry, pack_index| {
            if (pack_index == hint) continue;
            const offset = try lookupOffsetInEntry(self, allocator, io, pack_index, entry, oid) orelse continue;
            self.last_hit_pack = pack_index;
            return try decodeFromCachedPack(self, allocator, io, pack_index, offset, oid);
        }
        return null;
    }

    pub const PrefixObject = struct {
        kind: objects.Kind,
        len: usize,
        complete: bool,
    };

    /// Decodes up to `dst.len` prefix bytes of a non-delta packed object into caller-supplied
    /// storage with zero heap allocation. Returns null if the object is absent, delta-encoded,
    /// or crosses a pack window boundary (caller falls back to full `find`).
    pub fn findObjectPrefix(
        self: *Cache,
        allocator: std.mem.Allocator,
        io: std.Io,
        common: std.Io.Dir,
        oid: objects.Oid,
        dst: []u8,
    ) !?PrefixObject {
        try self.ensureLoaded(allocator, io, common);
        const count = self.entries.items.len;
        if (count == 0) return null;
        const hint = if (self.last_hit_pack < count) self.last_hit_pack else 0;
        if (try lookupOffsetInEntry(self, allocator, io, hint, &self.entries.items[hint], oid)) |offset| {
            return try decodePrefixFromCachedPack(self, allocator, io, hint, offset, dst);
        }
        for (self.entries.items, 0..) |*entry, pack_index| {
            if (pack_index == hint) continue;
            const offset = try lookupOffsetInEntry(self, allocator, io, pack_index, entry, oid) orelse continue;
            self.last_hit_pack = pack_index;
            return try decodePrefixFromCachedPack(self, allocator, io, pack_index, offset, dst);
        }
        return null;
    }

    pub fn has(self: *Cache, allocator: std.mem.Allocator, io: std.Io, common: std.Io.Dir, oid: objects.Oid) !bool {
        try self.ensureLoaded(allocator, io, common);
        const count = self.entries.items.len;
        if (count == 0) return false;
        const hint = if (self.last_hit_pack < count) self.last_hit_pack else 0;
        if (try lookupOffsetInEntry(self, allocator, io, hint, &self.entries.items[hint], oid) != null) {
            return true;
        }
        for (self.entries.items, 0..) |*entry, pack_index| {
            if (pack_index == hint) continue;
            if (try lookupOffsetInEntry(self, allocator, io, pack_index, entry, oid) != null) {
                self.last_hit_pack = pack_index;
                return true;
            }
        }
        return false;
    }

    pub fn findPrefix(
        self: *Cache,
        allocator: std.mem.Allocator,
        io: std.Io,
        common: std.Io.Dir,
        prefix_hex: []const u8,
        found: *?objects.Oid,
    ) !void {
        if (prefix_hex.len < 2 or prefix_hex.len > 40) return error.InvalidOid;
        var min_oid: objects.Oid = @splat(0);
        for (prefix_hex, 0..) |ch, i| {
            const digit = std.fmt.charToDigit(ch, 16) catch return error.InvalidOid;
            if ((i & 1) == 0) {
                min_oid[i / 2] = @as(u8, digit) << 4;
            } else {
                min_oid[i / 2] |= digit;
            }
        }
        const bucket: usize = min_oid[0];
        try self.ensureLoaded(allocator, io, common);
        for (self.entries.items, 0..) |*entry, pack_index| {
            try findPrefixInEntry(self, allocator, io, pack_index, entry, bucket, min_oid, prefix_hex, found);
        }
    }

    pub fn collectOids(
        self: *Cache,
        allocator: std.mem.Allocator,
        io: std.Io,
        common: std.Io.Dir,
        seen: *std.AutoHashMapUnmanaged(objects.Oid, void),
        out: *std.ArrayList(objects.Oid),
    ) !void {
        try self.ensureLoaded(allocator, io, common);
        for (self.entries.items) |*entry| {
            try collectOidsFromEntry(allocator, io, entry, seen, out);
        }
    }

    pub fn verifyAll(self: *Cache, allocator: std.mem.Allocator, io: std.Io, common: std.Io.Dir) !void {
        try self.ensureLoaded(allocator, io, common);
        for (self.entries.items) |*entry| {
            var idx_pack_checksum: objects.Oid = undefined;
            if (entry.indexSlice()) |index| {
                try verifyIndexChecksum(index);
                if (index.len < 40) return error.TruncatedIndex;
                idx_pack_checksum = index[index.len - 40 ..][0..20].*;
            } else {
                const idx_file = entry.idx_file orelse return error.InvalidIndex;
                try verifyIndexFileChecksum(io, idx_file, entry.idx_len);
                if (entry.idx_len < 40) return error.TruncatedIndex;
                if (try idx_file.readPositionalAll(io, &idx_pack_checksum, entry.idx_len - 40) != 20) return error.TruncatedIndex;
            }
            try self.ensurePackOpen(io, entry);
            const file = entry.file orelse return error.InvalidPack;
            var read_buf: [16384]u8 = undefined;
            var reader = file.reader(io, &read_buf);
            try reader.seekTo(0);
            var sha = sha1.Sha1.init();
            var remaining: u64 = entry.pack_len - 20;
            while (remaining > 0) {
                var chunk: [16384]u8 = undefined;
                const want = std.math.cast(usize, @min(remaining, chunk.len)) orelse return error.Overflow;
                reader.interface.readSliceAll(chunk[0..want]) catch |err| switch (err) {
                    error.EndOfStream => return error.TruncatedPack,
                    else => return err,
                };
                sha.update(chunk[0..want]);
                remaining -= want;
            }
            var expected: objects.Oid = undefined;
            reader.interface.readSliceAll(&expected) catch |err| switch (err) {
                error.EndOfStream => return error.TruncatedPack,
                else => return err,
            };
            const actual = sha.finalResult();
            if (!std.mem.eql(u8, &actual, &expected)) return error.InvalidPackChecksum;
            if (!std.mem.eql(u8, &idx_pack_checksum, &expected)) return error.InvalidPackChecksum;
        }
    }

    fn ensureCompressedScratch(self: *Cache, allocator: std.mem.Allocator, needed: usize) ![]u8 {
        if (needed > max_compressed_scratch_bytes) return error.InvalidPack;
        if (self.compressed_scratch) |buf| {
            if (buf.len >= needed) return buf;
            allocator.free(buf);
            self.compressed_scratch = null;
        }
        const alloc_len = @min(max_compressed_scratch_bytes, @max(needed, @as(usize, 65536)));
        const buf = try allocator.alloc(u8, alloc_len);
        self.compressed_scratch = buf;
        return buf;
    }

    pub fn invalidate(self: *Cache, allocator: std.mem.Allocator, io: std.Io) void {
        if (self.obj_cache) |cache| {
            for (cache) |*slot| {
                if (slot.valid) {
                    allocator.free(slot.data);
                }
            }
            allocator.free(cache);
            self.obj_cache = null;
        }
        self.cached_bytes = 0;
        if (self.idx_pages) |pages| {
            allocator.free(pages);
            self.idx_pages = null;
        }
        if (self.idx_page_tags) |tags| {
            allocator.free(tags);
            self.idx_page_tags = null;
        }
        for (&self.pack_wins) |*win| {
            if (win.buf) |buf| allocator.free(buf);
            win.* = .{};
        }
        self.pack_win_clock = 0;
        self.last_win_slot = 0;
        if (self.compressed_scratch) |scratch| {
            allocator.free(scratch);
            self.compressed_scratch = null;
        }
        for (self.entries.items) |*entry| {
            if (entry.file) |f| f.close(io);
            if (entry.pack_name.len > 0) allocator.free(entry.pack_name);
            if (entry.idx_mmap) |*mm| mm.destroy(io);
            if (entry.idx_file) |f| f.close(io);
            if (entry.index) |buf| allocator.free(buf);
        }
        self.entries.clearRetainingCapacity();
        if (self.pack_dir) |d| {
            d.close(io);
            self.pack_dir = null;
        }
        self.invalidatePackedRefs(allocator);
        self.loaded = false;
    }

    pub fn deinit(self: *Cache, allocator: std.mem.Allocator, io: std.Io) void {
        self.invalidate(allocator, io);
        self.entries.deinit(allocator);
    }
};

fn collectOidsFromEntry(
    allocator: std.mem.Allocator,
    io: std.Io,
    entry: *const Cache.Entry,
    seen: *std.AutoHashMapUnmanaged(objects.Oid, void),
    out: *std.ArrayList(objects.Oid),
) !void {
    const OffsetEntry = struct {
        offset: u64,
        oid: objects.Oid,

        fn lessThan(_: void, a: @This(), b: @This()) bool {
            return a.offset < b.offset;
        }
    };
    const count = entry.layout.count;
    const items = try allocator.alloc(OffsetEntry, count);
    defer allocator.free(items);
    if (entry.indexSlice()) |index| {
        const names_start = std.math.cast(usize, entry.layout.names_start) orelse return error.Overflow;
        for (0..count) |i| {
            const start = names_start + i * 20;
            items[i] = .{
                .offset = try entryOffsetFromSlice(index, entry.layout, i),
                .oid = index[start..][0..20].*,
            };
        }
    } else {
        const idx_file = entry.idx_file orelse return error.InvalidIndex;
        var i: usize = 0;
        while (i < count) {
            const batch: usize = @min(count - i, idx_search_buf_entries);
            const oid_pos = try std.math.add(u64, entry.layout.names_start, try std.math.mul(u64, i, 20));
            var oid_buf: [idx_search_buf_entries * 20]u8 = undefined;
            const oid_got = try idx_file.readPositionalAll(io, oid_buf[0 .. batch * 20], oid_pos);
            if (oid_got != batch * 20) return error.InvalidIndex;
            const off_pos = try std.math.add(u64, entry.layout.offset_start, try std.math.mul(u64, i, 4));
            var off_buf: [idx_search_buf_entries * 4]u8 = undefined;
            const off_got = try idx_file.readPositionalAll(io, off_buf[0 .. batch * 4], off_pos);
            if (off_got != batch * 4) return error.InvalidIndex;
            for (0..batch) |j| {
                const raw = readIntFast(u32, off_buf[j * 4 ..][0..4], .big);
                const offset: u64 = if ((raw & 0x80000000) == 0)
                    raw
                else blk: {
                    const large_index: u64 = raw & 0x7fffffff;
                    const large_pos = try std.math.add(u64, entry.layout.offsets_end, try std.math.mul(u64, large_index, 8));
                    if (large_pos > entry.idx_len - 40 or entry.idx_len - 40 - large_pos < 8) return error.InvalidIndex;
                    var raw8: [8]u8 = undefined;
                    if (try idx_file.readPositionalAll(io, &raw8, large_pos) != 8) return error.InvalidIndex;
                    break :blk readIntFast(u64, &raw8, .big);
                };
                items[i + j] = .{
                    .offset = offset,
                    .oid = oid_buf[j * 20 ..][0..20].*,
                };
            }
            i += batch;
        }
    }
    std.mem.sortUnstable(OffsetEntry, items, {}, OffsetEntry.lessThan);
    for (items) |item| {
        if (!seen.contains(item.oid)) {
            if (seen.count() >= max_local_pack_objects) return error.TooManyObjects;
            try seen.ensureUnusedCapacity(allocator, 1);
            try out.ensureUnusedCapacity(allocator, 1);
            seen.putAssumeCapacity(item.oid, {});
            out.appendAssumeCapacity(item.oid);
        }
    }
}

/// Returns caller-owned bytes or null when no pack contains oid.
pub fn find(allocator: std.mem.Allocator, io: std.Io, git: std.Io.Dir, oid: objects.Oid) !?Object {
    const dir = git.openDir(io, "objects/pack", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer dir.close(io);
    var iterator = dir.iterate();
    var visited: usize = 0;
    while (try iterator.next(io)) |entry| {
        visited += 1;
        if (visited > max_packs) return error.TooManyPacks;
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".idx")) continue;
        var opened_idx = try openIndex(allocator, io, dir, entry.name, inline_index_max_bytes, false);
        defer {
            if (opened_idx.index) |buf| allocator.free(buf);
            if (opened_idx.idx_mmap) |*mm| mm.destroy(io);
            if (opened_idx.idx_file) |f| f.close(io);
        }
        var name_buf: [256]u8 = undefined;
        const name = try std.mem.print(&name_buf, "{s}.pack", .{entry.name[0 .. entry.name.len - 4]});
        const opened = try openValidatedPack(io, dir, name);
        defer opened.file.close(io);
        const temp_entry: Cache.Entry = .{
            .index = opened_idx.index,
            .idx_file = opened_idx.idx_file,
            .idx_len = opened_idx.idx_len,
            .fanout = opened_idx.fanout,
            .layout = opened_idx.layout,
            .file = opened.file,
            .pack_len = opened.pack_len,
        };
        const offset = try lookupOffsetInEntry(null, null, io, 0, &temp_entry, oid) orelse continue;
        return try decodeFromFile(allocator, io, &temp_entry, offset);
    }
    return null;
}

const ParsedPackHeader = struct {
    kind: u8,
    expected_size: usize,
    base_offset: ?u64,
    data_pos: usize,
};

fn parsePackEntryHeader(
    cache: ?*Cache,
    allocator: std.mem.Allocator,
    io: std.Io,
    pack_index: usize,
    slice: []const u8,
    entry: *const Cache.Entry,
    object_offset: u64,
    truncated_is_window_end: bool,
) !?ParsedPackHeader {
    var pos: usize = 0;
    if (pos >= slice.len) return if (truncated_is_window_end) null else error.TruncatedPack;
    var byte = slice[pos];
    pos += 1;
    const kind = (byte >> 4) & 7;
    var size: u64 = byte & 15;
    var shift: usize = 4;
    while ((byte & 0x80) != 0) {
        if (shift > 60) return error.InvalidPack;
        if (pos >= slice.len) return if (truncated_is_window_end) null else error.TruncatedPack;
        byte = slice[pos];
        pos += 1;
        if (shift == 60 and (byte & 0x70) != 0) return error.Overflow;
        const amount = std.math.cast(u6, shift) orelse return error.Overflow;
        size |= @as(u64, byte & 0x7f) << amount;
        shift += 7;
    }
    if (size > objects.max_object_bytes) return error.ObjectTooLarge;
    const expected_size = std.math.cast(usize, size) orelse return error.Overflow;
    var base_offset: ?u64 = null;
    if (kind == 6) {
        if (pos >= slice.len) return if (truncated_is_window_end) null else error.TruncatedPack;
        byte = slice[pos];
        pos += 1;
        var distance: u64 = byte & 0x7f;
        for (0..10) |_| {
            if ((byte & 0x80) == 0) break;
            if (pos >= slice.len) return if (truncated_is_window_end) null else error.TruncatedPack;
            byte = slice[pos];
            pos += 1;
            distance = try std.math.add(u64, distance, 1);
            distance = try std.math.mul(u64, distance, 128);
            distance = try std.math.add(u64, distance, byte & 0x7f);
        }
        if ((byte & 0x80) != 0 or distance == 0 or distance > object_offset - 12) return error.InvalidPack;
        base_offset = object_offset - distance;
    } else if (kind == 7) {
        if (slice.len - pos < 20) return if (truncated_is_window_end) null else error.TruncatedPack;
        const base: objects.Oid = slice[pos..][0..20].*;
        pos += 20;
        base_offset = try lookupOffsetInEntry(cache, allocator, io, pack_index, entry, base) orelse return error.MissingDeltaBase;
    }
    return .{
        .kind = kind,
        .expected_size = expected_size,
        .base_offset = base_offset,
        .data_pos = pos,
    };
}

fn readPackEntryFromFile(
    cache: ?*Cache,
    allocator: std.mem.Allocator,
    io: std.Io,
    pack_index: usize,
    entry: *const Cache.Entry,
    pack_end: u64,
    object_offset: u64,
) !DecodedEntry {
    const file = entry.file orelse return error.InvalidPack;
    var read_buf: [8192]u8 = undefined;
    var reader = file.reader(io, &read_buf);
    try reader.seekTo(object_offset);
    var byte = reader.interface.takeByte() catch |err| switch (err) {
        error.EndOfStream => return error.TruncatedPack,
        else => return err,
    };
    const kind = (byte >> 4) & 7;
    var size: u64 = byte & 15;
    var shift: usize = 4;
    while ((byte & 0x80) != 0) {
        if (reader.logicalPos() >= pack_end or shift > 60) return error.InvalidPack;
        byte = reader.interface.takeByte() catch |err| switch (err) {
            error.EndOfStream => return error.TruncatedPack,
            else => return err,
        };
        if (shift == 60 and (byte & 0x70) != 0) return error.Overflow;
        const amount = std.math.cast(u6, shift) orelse return error.Overflow;
        size |= @as(u64, byte & 0x7f) << amount;
        shift += 7;
    }
    if (size > objects.max_object_bytes) return error.ObjectTooLarge;
    const expected_size = std.math.cast(usize, size) orelse return error.Overflow;
    var base_offset: ?u64 = null;
    if (kind == 6) {
        if (reader.logicalPos() >= pack_end) return error.TruncatedPack;
        byte = reader.interface.takeByte() catch |err| switch (err) {
            error.EndOfStream => return error.TruncatedPack,
            else => return err,
        };
        var distance: u64 = byte & 0x7f;
        for (0..10) |_| {
            if ((byte & 0x80) == 0) break;
            if (reader.logicalPos() >= pack_end) return error.TruncatedPack;
            byte = reader.interface.takeByte() catch |err| switch (err) {
                error.EndOfStream => return error.TruncatedPack,
                else => return err,
            };
            distance = try std.math.add(u64, distance, 1);
            distance = try std.math.mul(u64, distance, 128);
            distance = try std.math.add(u64, distance, byte & 0x7f);
        }
        if ((byte & 0x80) != 0 or distance == 0 or distance > object_offset - 12) return error.InvalidPack;
        base_offset = object_offset - distance;
    } else if (kind == 7) {
        if (reader.logicalPos() > pack_end or pack_end - reader.logicalPos() < 20) return error.TruncatedPack;
        var base: objects.Oid = undefined;
        reader.interface.readSliceAll(&base) catch |err| switch (err) {
            error.EndOfStream => return error.TruncatedPack,
            else => return err,
        };
        base_offset = try lookupOffsetInEntry(cache, allocator, io, pack_index, entry, base) orelse return error.MissingDeltaBase;
    }
    var inflater = std.compress.flate.Decompress.init(&reader.interface, .zlib, &.{});
    const payload = try inflateExact(allocator, &inflater.reader, expected_size);
    errdefer allocator.free(payload);
    if (reader.logicalPos() > pack_end) return error.InvalidPack;
    return .{
        .kind = kind,
        .base_offset = base_offset,
        .payload = payload,
    };
}

fn packWindowBytes(pack_len: u64) usize {
    return if (pack_len > large_pack_threshold_bytes)
        large_pack_window_bytes
    else
        small_pack_window_bytes;
}

fn absDiffU64(a: u64, b: u64) u64 {
    return if (a >= b) a - b else b - a;
}

fn fitsGcPackWindow(cache: *const Cache, pack_end: u64) bool {
    const entries = cache.entries.items;
    if (!cache.gc_read_ahead or entries.len == 0 or entries.len > pack_win_slots) return false;
    if (pack_end <= gc_max_inline_pack_bytes / entries.len) return true;
    if (pack_end > gc_max_inline_pack_bytes) return false;

    // Once all sizes are known, unequal packs may share the same total budget.
    var remaining: u64 = gc_max_inline_pack_bytes;
    for (entries) |*entry| {
        if (entry.pack_len == 0 or entry.pack_len > remaining) return false;
        remaining -= entry.pack_len;
    }
    return true;
}

// Leave a short tail to absorb rounding and small size variations.
// A tail under 512 bytes already triggers a fresh window for the next entry.
fn gcSequentialWindow(mean: u64) usize {
    const slack = 128;
    const budget = gc_pack_read_ahead_bytes - slack;
    if (mean < 4096 or mean > budget) return gc_pack_read_ahead_bytes;
    const size: usize = @intCast(mean);
    return budget / size * size + slack;
}

test "GC sequential windows fit whole estimated entries within the read budget" {
    try std.testing.expectEqual(240128, gcSequentialWindow(120000));
    try std.testing.expectEqual(7 * 32788 + 128, gcSequentialWindow(32788));
    try std.testing.expectEqual(gc_pack_read_ahead_bytes, gcSequentialWindow(0));
    try std.testing.expectEqual(gc_pack_read_ahead_bytes, gcSequentialWindow(std.math.maxInt(u64)));
}

fn selectPackWindow(
    cache: *Cache,
    allocator: std.mem.Allocator,
    io: std.Io,
    file: std.Io.File,
    pack_index: usize,
    entry: *Cache.Entry,
    pack_end: u64,
    object_offset: u64,
) !*PackWindow {
    cache.pack_win_clock +%= 1;
    const now = cache.pack_win_clock;

    // Fast path: check most recently used slot first.
    if (cache.last_win_slot < pack_win_slots) {
        const last = &cache.pack_wins[cache.last_win_slot];
        if (last.valid and last.pack_index == pack_index) {
            const last_end = last.start + last.len;
            if (object_offset >= last.start and object_offset < last_end and
                (last_end >= pack_end or last_end - object_offset >= 512))
            {
                last.last_used = now;
                return last;
            }
        }
    }

    var tail_idx: ?usize = null;
    var nearby_existing = false;
    var victim_idx: usize = 0;
    var victim_used: u64 = std.math.maxInt(u64);
    var found_empty = false;

    for (&cache.pack_wins, 0..) |*slot, i| {
        if (!slot.valid) {
            if (!found_empty) {
                victim_idx = i;
                found_empty = true;
            }
            continue;
        }
        if (slot.pack_index == pack_index) {
            const s_end = slot.start + slot.len;
            if (object_offset >= slot.start and object_offset < s_end) {
                if (s_end >= pack_end or s_end - object_offset >= 512) {
                    slot.last_used = now;
                    cache.last_win_slot = i;
                    return slot;
                }
                tail_idx = i;
                nearby_existing = true;
            } else if (object_offset + pack_win_nearby_bytes >= slot.start and
                object_offset <= s_end + pack_win_nearby_bytes)
            {
                nearby_existing = true;
            }
        }
        // Preserve complete packs while larger packs cycle through partial windows.
        if (cache.gc_read_ahead and slot.start == 0 and slot.pack_index < cache.entries.items.len and
            cache.entries.items[slot.pack_index].pack_len == slot.len + 20) continue;
        if (!found_empty and slot.last_used < victim_used) {
            victim_used = slot.last_used;
            victim_idx = i;
        }
    }

    const is_nearby = nearby_existing or
        (entry.has_last_read and absDiffU64(object_offset, entry.last_read_off) <= pack_win_nearby_bytes);
    const forward_scan = cache.gc_read_ahead and entry.has_last_read and
        object_offset >= entry.last_read_off and
        object_offset - entry.last_read_off <= gc_pack_read_ahead_bytes;
    const scattered = cache.gc_read_ahead and entry.has_last_read and entry.layout.count > 0 and
        absDiffU64(object_offset, entry.last_read_off) > gc_pack_read_ahead_bytes;
    const average_bytes = if (cache.gc_read_ahead and entry.layout.count != 0) entry.pack_len / entry.layout.count else 0;
    const medium_window_bytes = 16 * 1024;
    const inline_pack = fitsGcPackWindow(cache, pack_end);
    const window_bytes: usize = if (inline_pack)
        gc_max_inline_pack_bytes
    else if (scattered and average_bytes <= large_pack_window_bytes / 2 + 64)
        large_pack_window_bytes
    else if (scattered and average_bytes <= medium_window_bytes - 2048)
        medium_window_bytes
    else if (forward_scan)
        gcSequentialWindow(average_bytes)
    else if (entry.pack_len <= large_pack_threshold_bytes or is_nearby)
        small_pack_window_bytes
    else
        large_pack_window_bytes;
    const lead_bytes: u64 = if (forward_scan and average_bytes >= 4096) 0 else if (window_bytes >= small_pack_window_bytes) 4096 else 1024;
    const start: u64 = if (!inline_pack and object_offset > lead_bytes) object_offset - lead_bytes else 0;
    const read_len = std.math.cast(usize, @min(window_bytes, pack_end - start)) orelse return error.Overflow;

    const slot_idx = tail_idx orelse victim_idx;
    const slot = &cache.pack_wins[slot_idx];
    const buf = if (slot.buf) |existing| blk: {
        if (existing.len >= read_len) break :blk existing;
        const grown = try allocator.alloc(u8, read_len);
        allocator.free(existing);
        slot.buf = grown;
        break :blk grown;
    } else blk: {
        const alloc_buf = try allocator.alloc(u8, read_len);
        slot.buf = alloc_buf;
        break :blk alloc_buf;
    };

    const n = try file.readPositionalAll(io, buf[0..read_len], start);
    slot.valid = true;
    slot.pack_index = pack_index;
    slot.start = start;
    slot.len = n;
    slot.last_used = now;
    entry.last_read_off = object_offset;
    entry.has_last_read = true;
    cache.last_win_slot = slot_idx;
    return slot;
}

fn readPackEntryWindowed(
    cache: *Cache,
    allocator: std.mem.Allocator,
    io: std.Io,
    pack_index: usize,
    entry: *Cache.Entry,
    pack_end: u64,
    object_offset: u64,
) !DecodedEntry {
    const file = entry.file orelse return error.InvalidPack;
    const slot = try selectPackWindow(cache, allocator, io, file, pack_index, entry, pack_end, object_offset);
    const win = slot.buf orelse return error.InvalidPack;
    const win_end: u64 = slot.start + slot.len;
    if (object_offset >= slot.start and object_offset < win_end) {
        const rel = std.math.cast(usize, object_offset - slot.start) orelse return error.Overflow;
        const clamped_end = @min(win_end, pack_end);
        const avail = std.math.cast(usize, clamped_end - object_offset) orelse return error.Overflow;
        const truncated_is_window_end = clamped_end < pack_end;
        if (try parsePackEntryHeader(cache, allocator, io, pack_index, win[rel..][0..avail], entry, object_offset, truncated_is_window_end)) |hdr| {
            const payload = try allocator.alloc(u8, hdr.expected_size);
            errdefer allocator.free(payload);
            const win_data = win[rel + hdr.data_pos ..][0 .. avail - hdr.data_pos];
            const try_window = !truncated_is_window_end or hdr.expected_size <= 16384 or win_data.len >= hdr.expected_size / 3 + 64;
            // A partial Huffman decode is discarded on truncation. For GC, use the
            // pack's mean entry size to avoid decoding a likely short window twice.
            const likely_short = cache.gc_read_ahead and truncated_is_window_end and
                win_data.len < hdr.expected_size and win_data.len >= 3 and
                (win_data[2] & 6) != 0 and entry.layout.count != 0 and
                entry.pack_len / entry.layout.count > win_data.len;
            if (try_window and !likely_short) {
                if (zlib.inflateExact(win_data, payload)) |_| {
                    return .{
                        .kind = hdr.kind,
                        .base_offset = hdr.base_offset,
                        .payload = payload,
                    };
                } else |err| switch (err) {
                    error.TruncatedInput => {
                        if (!truncated_is_window_end) return error.InvalidPack;
                    },
                    else => return error.InvalidPack,
                }
            }
            const data_offset = try std.math.add(u64, object_offset, hdr.data_pos);
            if (data_offset < pack_end) {
                const remaining = pack_end - data_offset;
                // GC checks scattered duplicates. Avoid reading unrelated entries after each one.
                const min_read: usize = if (cache.gc_read_ahead) 4096 else 65536;
                const target_usize = @min(
                    max_compressed_scratch_bytes,
                    @max(min_read, try std.math.add(usize, hdr.expected_size, 1024)),
                );
                const read_len_u64 = @min(remaining, @as(u64, target_usize));
                const read_len = std.math.cast(usize, read_len_u64) orelse return error.Overflow;
                const scratch = try cache.ensureCompressedScratch(allocator, read_len);
                const prefix_len = if (cache.gc_read_ahead) @min(win_data.len, read_len) else 0;
                @memcpy(scratch[0..prefix_len], win_data[0..prefix_len]);
                const got = prefix_len + try file.readPositionalAll(io, scratch[prefix_len..read_len], data_offset + prefix_len);
                const scratch_truncated = data_offset + got < pack_end;
                if (zlib.inflateExact(scratch[0..got], payload)) |_| {
                    return .{
                        .kind = hdr.kind,
                        .base_offset = hdr.base_offset,
                        .payload = payload,
                    };
                } else |err| switch (err) {
                    error.TruncatedInput => {
                        if (!scratch_truncated) return error.InvalidPack;
                    },
                    else => return error.InvalidPack,
                }
            }
            allocator.free(payload);
        }
    }
    return readPackEntryFromFile(cache, allocator, io, pack_index, entry, pack_end, object_offset);
}

fn decodePrefixFromCachedPack(
    cache: *Cache,
    allocator: std.mem.Allocator,
    io: std.Io,
    pack_index: usize,
    initial: u64,
    dst: []u8,
) !?Cache.PrefixObject {
    if (cache.lookupObjCache(pack_index, initial)) |slot| {
        const n = @min(slot.data.len, dst.len);
        objects.copyBytes(dst[0..n], slot.data[0..n]);
        return .{
            .kind = slot.kind,
            .len = n,
            .complete = n == slot.data.len,
        };
    }
    const entry = &cache.entries.items[pack_index];
    try cache.ensurePackOpen(io, entry);
    if (entry.pack_len < 32 or entry.pack_len > max_local_pack_bytes) return error.InvalidPack;
    const pack_end: u64 = entry.pack_len - 20;
    if (initial < 12 or initial >= pack_end) return error.InvalidPack;
    const file = entry.file orelse return error.InvalidPack;
    const slot = try selectPackWindow(cache, allocator, io, file, pack_index, entry, pack_end, initial);
    const win = slot.buf orelse return null;
    const win_end: u64 = slot.start + slot.len;
    if (initial < slot.start or initial >= win_end) return null;
    const rel = std.math.cast(usize, initial - slot.start) orelse return error.Overflow;
    const clamped_end = @min(win_end, pack_end);
    const avail = std.math.cast(usize, clamped_end - initial) orelse return error.Overflow;
    const truncated_is_window_end = clamped_end < pack_end;
    const hdr = try parsePackEntryHeader(cache, allocator, io, pack_index, win[rel..][0..avail], entry, initial, truncated_is_window_end) orelse return null;
    if (hdr.base_offset != null) return null;
    const object_kind: objects.Kind = switch (hdr.kind) {
        1 => .commit,
        2 => .tree,
        3 => .blob,
        4 => .tag,
        else => return error.InvalidPack,
    };
    const want = @min(hdr.expected_size, dst.len);
    const win_data = win[rel + hdr.data_pos ..][0 .. avail - hdr.data_pos];
    const got = zlib.inflatePrefix(win_data, dst[0..want]) catch |err| switch (err) {
        error.TruncatedInput => return null,
        else => return error.InvalidPack,
    };
    return .{
        .kind = object_kind,
        .len = got,
        .complete = got == hdr.expected_size,
    };
}

fn decodeFromCachedPack(
    cache: *Cache,
    allocator: std.mem.Allocator,
    io: std.Io,
    pack_index: usize,
    initial: u64,
    expected_oid: objects.Oid,
) !FoundObject {
    if (cache.lookupObjCache(pack_index, initial)) |slot| {
        const copy = try objects.dupeBytes(allocator, slot.data);
        const verified = if (slot.verified_oid) |v| std.mem.eql(u8, &v, &expected_oid) else false;
        return .{
            .kind = slot.kind,
            .data = copy,
            .verified = verified,
            .pack_index = pack_index,
            .offset = initial,
        };
    }
    const entry = &cache.entries.items[pack_index];
    try cache.ensurePackOpen(io, entry);
    if (entry.pack_len < 32 or entry.pack_len > max_local_pack_bytes) return error.InvalidPack;
    const pack_end: u64 = entry.pack_len - 20;
    var chain: [max_delta_depth][]u8 = undefined;
    var chain_offsets: [max_delta_depth]u64 = @splat(0);
    var depth: usize = 0;
    defer for (chain[0..depth]) |delta| allocator.free(delta);
    var offset = initial;
    var total: usize = 0;
    for (0..max_delta_depth) |_| {
        if (offset < 12 or offset >= pack_end) return error.InvalidPack;
        if (depth > 0) {
            if (cache.lookupObjCache(pack_index, offset)) |slot| {
                const object_kind = slot.kind;
                depth -= 1;
                const first_delta = chain[depth];
                const first_delta_offset = chain_offsets[depth];
                const Owned = struct { data: []u8 };
                var payload: Owned = .{ .data = blk: {
                    defer allocator.free(first_delta);
                    break :blk try objects.applyDelta(allocator, slot.data, first_delta);
                } };
                errdefer allocator.free(payload.data);
                if (depth > 0) {
                    cache.storeObjCache(allocator, pack_index, first_delta_offset, object_kind, payload.data, null);
                }
                while (depth > 0) {
                    depth -= 1;
                    const delta = chain[depth];
                    const delta_offset = chain_offsets[depth];
                    defer allocator.free(delta);
                    const next = try objects.applyDelta(allocator, payload.data, delta);
                    allocator.free(payload.data);
                    payload.data = next;
                    if (depth > 0) {
                        cache.storeObjCache(allocator, pack_index, delta_offset, object_kind, payload.data, null);
                    }
                }
                return .{
                    .kind = object_kind,
                    .data = payload.data,
                    .verified = false,
                    .pack_index = pack_index,
                    .offset = initial,
                };
            }
        }
        const decoded = try readPackEntryWindowed(cache, allocator, io, pack_index, entry, pack_end, offset);
        const Owned = struct { data: []u8 };
        var payload: Owned = .{ .data = decoded.payload };
        errdefer allocator.free(payload.data);
        total = try std.math.add(usize, total, payload.data.len);
        if (total > max_pack_bytes) return error.DeltaChainTooLarge;
        if (decoded.base_offset) |base| {
            if (depth >= chain.len) return error.DeltaChainTooDeep;
            chain[depth] = payload.data;
            chain_offsets[depth] = offset;
            depth += 1;
            offset = base;
            continue;
        }
        const object_kind: objects.Kind = switch (decoded.kind) {
            1 => .commit,
            2 => .tree,
            3 => .blob,
            4 => .tag,
            else => return error.InvalidPack,
        };
        if (depth > 0) {
            cache.storeObjCache(allocator, pack_index, offset, object_kind, payload.data, null);
        }
        while (depth > 0) {
            depth -= 1;
            const delta = chain[depth];
            const delta_offset = chain_offsets[depth];
            defer allocator.free(delta);
            const next = try objects.applyDelta(allocator, payload.data, delta);
            allocator.free(payload.data);
            payload.data = next;
            if (depth > 0) {
                cache.storeObjCache(allocator, pack_index, delta_offset, object_kind, payload.data, null);
            }
        }
        return .{
            .kind = object_kind,
            .data = payload.data,
            .verified = false,
            .pack_index = pack_index,
            .offset = initial,
        };
    }
    return error.DeltaChainTooDeep;
}

/// Returns caller-owned uncompressed data decoded directly from an open pack file.
fn decodeFromFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    entry: *const Cache.Entry,
    initial: u64,
) !Object {
    if (entry.pack_len < 32 or entry.pack_len > max_local_pack_bytes) return error.InvalidPack;
    const pack_end: u64 = entry.pack_len - 20;
    var chain: [max_delta_depth][]u8 = undefined;
    var depth: usize = 0;
    defer for (chain[0..depth]) |delta| allocator.free(delta);
    var offset = initial;
    var total: usize = 0;
    for (0..max_delta_depth) |_| {
        if (offset < 12 or offset >= pack_end) return error.InvalidPack;
        const decoded = try readPackEntryFromFile(null, allocator, io, 0, entry, pack_end, offset);
        const Owned = struct { data: []u8 };
        var payload: Owned = .{ .data = decoded.payload };
        errdefer allocator.free(payload.data);
        total = try std.math.add(usize, total, payload.data.len);
        if (total > max_pack_bytes) return error.DeltaChainTooLarge;
        if (decoded.base_offset) |base| {
            if (depth >= chain.len) return error.DeltaChainTooDeep;
            chain[depth] = payload.data;
            depth += 1;
            offset = base;
            continue;
        }
        const object_kind: objects.Kind = switch (decoded.kind) {
            1 => .commit,
            2 => .tree,
            3 => .blob,
            4 => .tag,
            else => return error.InvalidPack,
        };
        while (depth > 0) {
            depth -= 1;
            const delta = chain[depth];
            defer allocator.free(delta);
            const next = try objects.applyDelta(allocator, payload.data, delta);
            allocator.free(payload.data);
            payload.data = next;
        }
        return .{ .kind = object_kind, .data = payload.data };
    }
    return error.DeltaChainTooDeep;
}

test "index and pack reject truncated input" {
    try std.testing.expectError(error.InvalidIndex, indexOffset("", @splat(0)));
    try std.testing.expectError(error.InvalidIndex, verifyIndexChecksum(""));
    try std.testing.expectError(error.InvalidPack, validatePackHeader("PACK", 4));
}

test "streamed seeked idx lookup, prefix search, collectOids, verifyAll, and 64-bit offsets" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    try std.testing.expectEqual(small_pack_window_bytes, packWindowBytes(large_pack_threshold_bytes));
    try std.testing.expectEqual(large_pack_window_bytes, packWindowBytes(large_pack_threshold_bytes + 1));

    const total_entries: usize = 450;
    var oids: [total_entries]objects.Oid = @splat(@splat(0));
    var offsets: [total_entries]u64 = @splat(0);
    for (0..total_entries) |i| {
        var oid: objects.Oid = @splat(0);
        oid[0] = 0xab;
        oid[1] = @truncate(i >> 8);
        oid[2] = @truncate(i);
        oid[19] = 0x5a;
        oids[i] = oid;
        // Put last entry in the 64-bit large offset table (> 4 GiB) and invert order so sort is tested.
        if (i == total_entries - 1) {
            offsets[i] = 0x1_0000_1234;
        } else {
            offsets[i] = 12 + @as(u64, total_entries - i) * 100;
        }
    }

    var idx_buf: std.Io.Writer.Allocating = .init(allocator);
    defer idx_buf.deinit();
    try idx_buf.writer.writeInt(u32, 0xff744f63, .big);
    try idx_buf.writer.writeInt(u32, 2, .big);
    for (0..256) |bucket| {
        const count_u32: u32 = if (bucket < 0xab) 0 else total_entries;
        try idx_buf.writer.writeInt(u32, count_u32, .big);
    }
    for (oids) |oid| try idx_buf.writer.writeAll(&oid);
    for (0..total_entries) |_| try idx_buf.writer.writeInt(u32, 0, .big);
    for (offsets) |off| {
        if (off >= 0x80000000) {
            try idx_buf.writer.writeInt(u32, 0x80000000, .big);
        } else {
            const small = std.math.cast(u32, off) orelse return error.Overflow;
            try idx_buf.writer.writeInt(u32, small, .big);
        }
    }
    try idx_buf.writer.writeInt(u64, 0x1_0000_1234, .big);
    const pack_checksum: objects.Oid = @splat(0x11);
    try idx_buf.writer.writeAll(&pack_checksum);
    var idx_checksum: objects.Oid = undefined;
    std.crypto.hash.Sha1.hash(idx_buf.written(), &idx_checksum, .{});
    try idx_buf.writer.writeAll(&idx_checksum);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "test.idx", .data = idx_buf.written() });
    try tmp.dir.writeFile(io, .{ .sub_path = "dummy.pack", .data = "PACK" });

    // Force streamed seeked mode by passing inline_threshold = 0.
    const opened_idx = try openIndex(allocator, io, tmp.dir, "test.idx", 0, false);
    defer {
        if (opened_idx.index) |buf| allocator.free(buf);
        if (opened_idx.idx_file) |f| f.close(io);
    }
    try std.testing.expect(opened_idx.index == null);
    try std.testing.expect(opened_idx.idx_file != null);

    const dummy_pack = try tmp.dir.openFile(io, "dummy.pack", .{});
    defer dummy_pack.close(io);
    const entry: Cache.Entry = .{
        .index = opened_idx.index,
        .idx_file = opened_idx.idx_file,
        .idx_len = opened_idx.idx_len,
        .fanout = opened_idx.fanout,
        .layout = opened_idx.layout,
        .file = dummy_pack,
        .pack_len = 0,
    };

    // Lookup first, middle, and 64-bit large-offset last entry (uncached and page-cached).
    try std.testing.expectEqual(@as(?u64, offsets[0]), try lookupOffsetInEntry(null, null, io, 0, &entry, oids[0]));
    try std.testing.expectEqual(@as(?u64, offsets[225]), try lookupOffsetInEntry(null, null, io, 0, &entry, oids[225]));
    try std.testing.expectEqual(@as(?u64, 0x1_0000_1234), try lookupOffsetInEntry(null, null, io, 0, &entry, oids[total_entries - 1]));
    const missing: objects.Oid = @splat(0xab);
    try std.testing.expectEqual(@as(?u64, null), try lookupOffsetInEntry(null, null, io, 0, &entry, missing));

    var cache: Cache = .init;
    defer cache.deinit(allocator, io);
    try std.testing.expect(cache.idx_pages == null);
    try std.testing.expectEqual(@as(?u64, offsets[0]), try lookupOffsetInEntry(&cache, allocator, io, 0, &entry, oids[0]));
    try std.testing.expect(cache.idx_pages != null);
    try std.testing.expectEqual(@as(?u64, offsets[225]), try lookupOffsetInEntry(&cache, allocator, io, 0, &entry, oids[225]));
    try std.testing.expectEqual(@as(?u64, 0x1_0000_1234), try lookupOffsetInEntry(&cache, allocator, io, 0, &entry, oids[total_entries - 1]));
    try std.testing.expectEqual(@as(?u64, null), try lookupOffsetInEntry(&cache, allocator, io, 0, &entry, missing));

    // Unique prefix lookup and ambiguous prefix rejection.
    var found: ?objects.Oid = null;
    const last_oid = oids[total_entries - 1];
    const hex_last = objects.formatOid(last_oid);
    var min_oid_last: objects.Oid = @splat(0);
    min_oid_last[0] = last_oid[0];
    min_oid_last[1] = last_oid[1];
    min_oid_last[2] = last_oid[2];
    try findPrefixInEntry(&cache, allocator, io, 0, &entry, 0xab, min_oid_last, hex_last[0..6], &found);
    try std.testing.expectEqual(@as(?objects.Oid, last_oid), found);

    var ambig_found: ?objects.Oid = null;
    var min_ambig: objects.Oid = @splat(0);
    min_ambig[0] = 0xab;
    try std.testing.expectError(
        error.AmbiguousObject,
        findPrefixInEntry(&cache, allocator, io, 0, &entry, 0xab, min_ambig, "ab00", &ambig_found),
    );

    // Streaming checksum verification.
    const idx_file = opened_idx.idx_file orelse return error.InvalidIndex;
    try verifyIndexFileChecksum(io, idx_file, opened_idx.idx_len);

    // collectOids returns entries sorted by u64 offset (so 64-bit last entry is last).
    var seen: std.AutoHashMapUnmanaged(objects.Oid, void) = .empty;
    defer seen.deinit(allocator);
    var out: std.ArrayList(objects.Oid) = .empty;
    defer out.deinit(allocator);
    try collectOidsFromEntry(allocator, io, &entry, &seen, &out);
    try std.testing.expectEqual(total_entries, out.items.len);
    try std.testing.expectEqual(oids[total_entries - 2], out.items[0]);
    try std.testing.expectEqual(oids[total_entries - 1], out.items[total_entries - 1]);
}
