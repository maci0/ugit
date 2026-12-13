// SPDX-License-Identifier: GPL-3.0-only
//! Bounded Git pack v2/v3 reader with fanout-indexed lookup and cached pack handles.
const std = @import("std");
const objects = @import("objects.zig");

pub const max_pack_bytes: usize = 64 * 1024 * 1024;
pub const max_pack_objects: usize = 1000000;
const max_packs: usize = 1024;
const max_delta_depth: usize = 64;
const obj_cache_slots: usize = 256;
const max_obj_cache_bytes: usize = 2 * 1024 * 1024;
const max_cached_obj_bytes: usize = 256 * 1024;
const read_window_bytes: usize = 64 * 1024;
pub const Object = struct { kind: objects.Kind, data: []u8 };
pub const FoundObject = struct {
    kind: objects.Kind,
    data: []u8,
    verified: bool,
    pack_index: usize,
    offset: usize,
};

const ObjSlot = struct {
    valid: bool = false,
    pack_index: usize = 0,
    offset: usize = 0,
    kind: objects.Kind = .blob,
    data: []u8 = &.{},
    verified_oid: ?objects.Oid = null,
};

const DecodedEntry = struct {
    kind: u8,
    base_offset: ?usize,
    payload: []u8,
};

const IndexLayout = struct {
    count: usize,
    names_start: usize,
    offset_start: usize,
    offsets_end: usize,
};

const OpenedPack = struct {
    file: std.Io.File,
    pack_len: u64,
};

fn readBe(bytes: []const u8, offset: usize) !u32 {
    if (offset > bytes.len or bytes.len - offset < 4) return error.TruncatedPack;
    return std.mem.readInt(u32, bytes[offset..][0..4], .big);
}

fn parseIndexLayout(index: []const u8) !IndexLayout {
    if (index.len < 1072 or try readBe(index, 0) != 0xff744f63 or try readBe(index, 4) != 2) return error.InvalidIndex;
    const count_u32 = try readBe(index, 1028);
    if (count_u32 > max_pack_objects) return error.TooManyObjects;
    const count: usize = count_u32;
    const names_start: usize = 1032;
    const name_bytes = try std.math.mul(usize, count, 20);
    const offset_start = try std.math.add(usize, names_start, try std.math.mul(usize, count, 24));
    const offsets_end = try std.math.add(usize, offset_start, try std.math.mul(usize, count, 4));
    if (offsets_end > index.len - 40 or name_bytes > index.len - names_start) return error.InvalidIndex;
    return .{
        .count = count,
        .names_start = names_start,
        .offset_start = offset_start,
        .offsets_end = offsets_end,
    };
}

fn validatePackHeader(header: []const u8, pack_len: u64) !void {
    if (header.len < 12 or pack_len < 32 or pack_len > max_pack_bytes) return error.InvalidPack;
    if (!std.mem.eql(u8, header[0..4], "PACK")) return error.InvalidPack;
    const version = try readBe(header, 4);
    if (version != 2 and version != 3) return error.InvalidPack;
    if (try readBe(header, 8) > max_pack_objects) return error.TooManyObjects;
}

fn openValidatedPack(io: std.Io, dir: std.Io.Dir, name: []const u8) !OpenedPack {
    const file = try dir.openFile(io, name, .{});
    errdefer file.close(io);
    const stat = try file.stat(io);
    if (stat.size < 32 or stat.size > max_pack_bytes) return error.InvalidPack;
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
    var digest: objects.Oid = undefined;
    std.crypto.hash.Sha1.hash(index[0 .. index.len - 20], &digest, .{});
    if (!std.mem.eql(u8, &digest, index[index.len - 20 ..])) return error.InvalidIndexChecksum;
}

fn entryOffset(index: []const u8, layout: IndexLayout, entry_index: usize) !usize {
    const value = try readBe(index, layout.offset_start + entry_index * 4);
    if ((value & 0x80000000) == 0) return std.math.cast(usize, value) orelse error.Overflow;
    const large_index = value & 0x7fffffff;
    const large_position = try std.math.add(usize, layout.offsets_end, try std.math.mul(usize, large_index, 8));
    if (large_position > index.len - 40 or index.len - 40 - large_position < 8) return error.InvalidIndex;
    const large = std.mem.readInt(u64, index[large_position..][0..8], .big);
    return std.math.cast(usize, large) orelse error.Overflow;
}

pub fn lookupOffset(index: []const u8, oid: objects.Oid) !?usize {
    const layout = try parseIndexLayout(index);
    const bucket: usize = oid[0];
    var low: usize = if (bucket == 0) 0 else try readBe(index, 8 + (bucket - 1) * 4);
    var high: usize = try readBe(index, 8 + bucket * 4);
    if (low > high or high > layout.count) return error.InvalidIndex;
    while (low < high) {
        const mid = low + (high - low) / 2;
        const position = layout.names_start + mid * 20;
        switch (std.mem.order(u8, index[position..][0..20], &oid)) {
            .lt => low = mid + 1,
            .gt => high = mid,
            .eq => return try entryOffset(index, layout, mid),
        }
    }
    return null;
}

pub fn indexOffset(index: []const u8, oid: objects.Oid) !?usize {
    return lookupOffset(index, oid);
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

fn objCacheSlot(pack_index: usize, offset: usize) usize {
    return (((pack_index *% 0x9e3779b9) ^ (offset *% 0x85ebca6b)) ^ (offset >> 7)) & (obj_cache_slots - 1);
}

/// Lazily loaded bounded cache of pack indexes, open pack file handles, decoded objects, and packed-refs.
pub const Cache = struct {
    pub const Entry = struct {
        index: []u8,
        file: std.Io.File,
        pack_len: u64,
        window: ?[]u8 = null,
        window_start: u64 = 0,
        window_len: usize = 0,
    };

    entries: std.ArrayList(Entry),
    loaded: bool,
    obj_cache: [obj_cache_slots]ObjSlot,
    cached_bytes: usize,
    packed_refs: ?[]u8,
    packed_refs_loaded: bool,

    pub const init: Cache = .{
        .entries = .empty,
        .loaded = false,
        .obj_cache = @splat(.{}),
        .cached_bytes = 0,
        .packed_refs = null,
        .packed_refs_loaded = false,
    };

    fn ensureLoaded(self: *Cache, allocator: std.mem.Allocator, io: std.Io, common: std.Io.Dir) !void {
        if (self.loaded) return;
        errdefer self.invalidate(allocator, io);
        const dir = common.openDir(io, "objects/pack", .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => {
                self.loaded = true;
                return;
            },
            else => return err,
        };
        defer dir.close(io);
        var iterator = dir.iterate();
        var visited: usize = 0;
        while (try iterator.next(io)) |entry| {
            visited += 1;
            if (visited > max_packs) return error.TooManyPacks;
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".idx")) continue;
            if (self.entries.items.len >= max_packs) return error.TooManyPacks;
            const index = try dir.readFileAlloc(io, entry.name, allocator, .limited(max_pack_bytes));
            errdefer allocator.free(index);
            _ = try parseIndexLayout(index);
            var name_buf: [256]u8 = undefined;
            const pack_name = try std.mem.print(&name_buf, "{s}.pack", .{entry.name[0 .. entry.name.len - 4]});
            const opened = try openValidatedPack(io, dir, pack_name);
            errdefer opened.file.close(io);
            try self.entries.append(allocator, .{
                .index = index,
                .file = opened.file,
                .pack_len = opened.pack_len,
            });
        }
        self.loaded = true;
    }

    fn lookupObjCache(self: *const Cache, pack_index: usize, offset: usize) ?*const ObjSlot {
        const slot = &self.obj_cache[objCacheSlot(pack_index, offset)];
        if (slot.valid and slot.pack_index == pack_index and slot.offset == offset) {
            return slot;
        }
        return null;
    }

    fn evictForSpace(self: *Cache, allocator: std.mem.Allocator, target_idx: usize, needed: usize) void {
        const target_len: usize = if (self.obj_cache[target_idx].valid) self.obj_cache[target_idx].data.len else 0;
        var i: usize = 1;
        while (i < obj_cache_slots) : (i += 1) {
            if (needed <= max_obj_cache_bytes - (self.cached_bytes - target_len)) return;
            const pos = (target_idx + i) & (obj_cache_slots - 1);
            const s = &self.obj_cache[pos];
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
        offset: usize,
        kind: objects.Kind,
        data: []const u8,
        verified_oid: ?objects.Oid,
    ) void {
        if (data.len > max_cached_obj_bytes) return;
        const idx = objCacheSlot(pack_index, offset);
        const slot = &self.obj_cache[idx];
        if (slot.valid and slot.pack_index == pack_index and slot.offset == offset) {
            if (verified_oid != null) slot.verified_oid = verified_oid;
            return;
        }
        const existing_len: usize = if (slot.valid) slot.data.len else 0;
        if (data.len > max_obj_cache_bytes - (self.cached_bytes - existing_len)) {
            self.evictForSpace(allocator, idx, data.len);
        }
        const existing_after: usize = if (slot.valid) slot.data.len else 0;
        if (data.len > max_obj_cache_bytes - (self.cached_bytes - existing_after)) return;
        const copy = allocator.dupe(u8, data) catch |err| switch (err) {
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

    pub fn markVerified(self: *Cache, pack_index: usize, offset: usize, oid: objects.Oid) void {
        const slot = &self.obj_cache[objCacheSlot(pack_index, offset)];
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

    /// Returns caller-owned bytes or null when no cached pack contains oid.
    pub fn find(self: *Cache, allocator: std.mem.Allocator, io: std.Io, common: std.Io.Dir, oid: objects.Oid) !?FoundObject {
        try self.ensureLoaded(allocator, io, common);
        for (self.entries.items, 0..) |entry, pack_index| {
            const offset = try lookupOffset(entry.index, oid) orelse continue;
            return try decodeFromCachedPack(self, allocator, io, pack_index, offset, oid);
        }
        return null;
    }

    pub fn has(self: *Cache, allocator: std.mem.Allocator, io: std.Io, common: std.Io.Dir, oid: objects.Oid) !bool {
        try self.ensureLoaded(allocator, io, common);
        for (self.entries.items) |entry| {
            if (try lookupOffset(entry.index, oid) != null) return true;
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
        const hi = std.fmt.charToDigit(prefix_hex[0], 16) catch return error.InvalidOid;
        const lo = std.fmt.charToDigit(prefix_hex[1], 16) catch return error.InvalidOid;
        const bucket: usize = (@as(usize, hi) << 4) | lo;
        try self.ensureLoaded(allocator, io, common);
        for (self.entries.items) |entry| {
            const layout = try parseIndexLayout(entry.index);
            const low: usize = if (bucket == 0) 0 else try readBe(entry.index, 8 + (bucket - 1) * 4);
            const high: usize = try readBe(entry.index, 8 + bucket * 4);
            if (low > high or high > layout.count) return error.InvalidIndex;
            for (low..high) |i| {
                const position = layout.names_start + i * 20;
                const oid: objects.Oid = entry.index[position..][0..20].*;
                const hex = objects.formatOid(oid);
                if (std.ascii.eqlIgnoreCase(hex[0..prefix_hex.len], prefix_hex)) {
                    if (found.*) |existing| {
                        if (!std.mem.eql(u8, &existing, &oid)) return error.AmbiguousObject;
                    } else {
                        found.* = oid;
                    }
                }
            }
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
        const OffsetEntry = struct {
            offset: usize,
            oid: objects.Oid,

            fn lessThan(_: void, a: @This(), b: @This()) bool {
                return a.offset < b.offset;
            }
        };
        try self.ensureLoaded(allocator, io, common);
        for (self.entries.items) |entry| {
            const layout = try parseIndexLayout(entry.index);
            const items = try allocator.alloc(OffsetEntry, layout.count);
            defer allocator.free(items);
            for (0..layout.count) |i| {
                const start = layout.names_start + i * 20;
                items[i] = .{
                    .offset = try entryOffset(entry.index, layout, i),
                    .oid = entry.index[start..][0..20].*,
                };
            }
            std.mem.sortUnstable(OffsetEntry, items, {}, OffsetEntry.lessThan);
            for (items) |item| {
                if (!seen.contains(item.oid)) {
                    if (seen.count() >= max_pack_objects) return error.TooManyObjects;
                    try seen.ensureUnusedCapacity(allocator, 1);
                    try out.ensureUnusedCapacity(allocator, 1);
                    seen.putAssumeCapacity(item.oid, {});
                    out.appendAssumeCapacity(item.oid);
                }
            }
        }
    }

    pub fn verifyAll(self: *Cache, allocator: std.mem.Allocator, io: std.Io, common: std.Io.Dir) !void {
        try self.ensureLoaded(allocator, io, common);
        for (self.entries.items) |entry| {
            try verifyIndexChecksum(entry.index);
            var read_buf: [16384]u8 = undefined;
            var reader = entry.file.reader(io, &read_buf);
            try reader.seekTo(0);
            var sha = std.crypto.hash.Sha1.init(.{});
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
        }
    }

    pub fn invalidate(self: *Cache, allocator: std.mem.Allocator, io: std.Io) void {
        for (&self.obj_cache) |*slot| {
            if (slot.valid) {
                allocator.free(slot.data);
                slot.* = .{};
            }
        }
        self.cached_bytes = 0;
        for (self.entries.items) |entry| {
            if (entry.window) |win| allocator.free(win);
            entry.file.close(io);
            allocator.free(entry.index);
        }
        self.entries.clearRetainingCapacity();
        self.invalidatePackedRefs(allocator);
        self.loaded = false;
    }

    pub fn deinit(self: *Cache, allocator: std.mem.Allocator, io: std.Io) void {
        self.invalidate(allocator, io);
        self.entries.deinit(allocator);
    }
};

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
        const index = try dir.readFileAlloc(io, entry.name, allocator, .limited(max_pack_bytes));
        defer allocator.free(index);
        const offset = try lookupOffset(index, oid) orelse continue;
        var name_buf: [256]u8 = undefined;
        const name = try std.mem.print(&name_buf, "{s}.pack", .{entry.name[0 .. entry.name.len - 4]});
        const opened = try openValidatedPack(io, dir, name);
        defer opened.file.close(io);
        return try decodeFromFile(allocator, io, opened.file, opened.pack_len, index, offset);
    }
    return null;
}

fn tryReadPackEntryFromSlice(
    allocator: std.mem.Allocator,
    slice: []const u8,
    index: []const u8,
    object_offset: usize,
    truncated_is_window_end: bool,
) !?DecodedEntry {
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
    var base_offset: ?usize = null;
    if (kind == 6) {
        if (pos >= slice.len) return if (truncated_is_window_end) null else error.TruncatedPack;
        byte = slice[pos];
        pos += 1;
        var distance: usize = byte & 0x7f;
        for (0..10) |_| {
            if ((byte & 0x80) == 0) break;
            if (pos >= slice.len) return if (truncated_is_window_end) null else error.TruncatedPack;
            byte = slice[pos];
            pos += 1;
            distance = try std.math.add(usize, distance, 1);
            distance = try std.math.mul(usize, distance, 128);
            distance = try std.math.add(usize, distance, byte & 0x7f);
        }
        if ((byte & 0x80) != 0 or distance == 0 or distance > object_offset - 12) return error.InvalidPack;
        base_offset = object_offset - distance;
    } else if (kind == 7) {
        if (slice.len - pos < 20) return if (truncated_is_window_end) null else error.TruncatedPack;
        const base: objects.Oid = slice[pos..][0..20].*;
        pos += 20;
        base_offset = try lookupOffset(index, base) orelse return error.MissingDeltaBase;
    }
    var fixed = std.Io.Reader.fixed(slice[pos..]);
    var inflater = std.compress.flate.Decompress.init(&fixed, .zlib, &.{});
    const payload = inflateExact(allocator, &inflater.reader, expected_size) catch |err| switch (err) {
        error.ReadFailed => {
            if (truncated_is_window_end) {
                if (inflater.err) |inflate_err| {
                    if (inflate_err == error.EndOfStream) return null;
                }
            }
            return err;
        },
        else => return err,
    };
    return .{
        .kind = kind,
        .base_offset = base_offset,
        .payload = payload,
    };
}

fn readPackEntryFromFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    file: std.Io.File,
    index: []const u8,
    pack_end: usize,
    object_offset: usize,
) !DecodedEntry {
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
    var base_offset: ?usize = null;
    if (kind == 6) {
        if (reader.logicalPos() >= pack_end) return error.TruncatedPack;
        byte = reader.interface.takeByte() catch |err| switch (err) {
            error.EndOfStream => return error.TruncatedPack,
            else => return err,
        };
        var distance: usize = byte & 0x7f;
        for (0..10) |_| {
            if ((byte & 0x80) == 0) break;
            if (reader.logicalPos() >= pack_end) return error.TruncatedPack;
            byte = reader.interface.takeByte() catch |err| switch (err) {
                error.EndOfStream => return error.TruncatedPack,
                else => return err,
            };
            distance = try std.math.add(usize, distance, 1);
            distance = try std.math.mul(usize, distance, 128);
            distance = try std.math.add(usize, distance, byte & 0x7f);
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
        base_offset = try lookupOffset(index, base) orelse return error.MissingDeltaBase;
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

fn readPackEntryWindowed(
    allocator: std.mem.Allocator,
    io: std.Io,
    entry: *Cache.Entry,
    pack_end: usize,
    object_offset: usize,
) !DecodedEntry {
    const win = entry.window orelse blk: {
        const buf = try allocator.alloc(u8, read_window_bytes);
        entry.window = buf;
        break :blk buf;
    };
    const offset_u64: u64 = object_offset;
    const pack_end_u64: u64 = pack_end;
    var win_end: u64 = entry.window_start + entry.window_len;
    const needs_refill = entry.window_len == 0 or
        offset_u64 < entry.window_start or
        offset_u64 >= win_end or
        (win_end < pack_end_u64 and win_end - offset_u64 < 512);
    if (needs_refill) {
        const start: u64 = if (offset_u64 > 4096) offset_u64 - 4096 else 0;
        const n = try entry.file.readPositionalAll(io, win, start);
        entry.window_start = start;
        entry.window_len = n;
        win_end = start + n;
    }
    if (offset_u64 >= entry.window_start and offset_u64 < win_end) {
        const rel = std.math.cast(usize, offset_u64 - entry.window_start) orelse return error.Overflow;
        const clamped_end = @min(win_end, pack_end_u64);
        const avail = std.math.cast(usize, clamped_end - offset_u64) orelse return error.Overflow;
        const truncated_is_window_end = clamped_end < pack_end_u64;
        if (try tryReadPackEntryFromSlice(allocator, win[rel..][0..avail], entry.index, object_offset, truncated_is_window_end)) |decoded| {
            return decoded;
        }
    }
    return readPackEntryFromFile(allocator, io, entry.file, entry.index, pack_end, object_offset);
}

fn decodeFromCachedPack(
    cache: *Cache,
    allocator: std.mem.Allocator,
    io: std.Io,
    pack_index: usize,
    initial: usize,
    expected_oid: objects.Oid,
) !FoundObject {
    if (cache.lookupObjCache(pack_index, initial)) |slot| {
        const copy = try allocator.dupe(u8, slot.data);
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
    if (entry.pack_len < 32 or entry.pack_len > max_pack_bytes) return error.InvalidPack;
    const pack_end = std.math.cast(usize, entry.pack_len - 20) orelse return error.Overflow;
    var chain: [max_delta_depth][]u8 = undefined;
    var chain_offsets: [max_delta_depth]usize = @splat(0);
    var depth: usize = 0;
    defer for (chain[0..depth]) |delta| allocator.free(delta);
    var offset = initial;
    var total: usize = 0;
    for (0..max_delta_depth) |_| {
        if (offset < 12 or offset >= pack_end) return error.InvalidPack;
        if (depth > 0) {
            if (cache.lookupObjCache(pack_index, offset)) |slot| {
                const object_kind = slot.kind;
                const Owned = struct { data: []u8 };
                var payload: Owned = .{ .data = try allocator.dupe(u8, slot.data) };
                errdefer allocator.free(payload.data);
                while (depth > 0) {
                    depth -= 1;
                    const delta = chain[depth];
                    const delta_offset = chain_offsets[depth];
                    defer allocator.free(delta);
                    const next = try objects.applyDelta(allocator, payload.data, delta);
                    allocator.free(payload.data);
                    payload.data = next;
                    cache.storeObjCache(allocator, pack_index, delta_offset, object_kind, payload.data, null);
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
        const decoded = try readPackEntryWindowed(allocator, io, entry, pack_end, offset);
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
        cache.storeObjCache(allocator, pack_index, offset, object_kind, payload.data, null);
        while (depth > 0) {
            depth -= 1;
            const delta = chain[depth];
            const delta_offset = chain_offsets[depth];
            defer allocator.free(delta);
            const next = try objects.applyDelta(allocator, payload.data, delta);
            allocator.free(payload.data);
            payload.data = next;
            cache.storeObjCache(allocator, pack_index, delta_offset, object_kind, payload.data, null);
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
    file: std.Io.File,
    pack_len: u64,
    index: []const u8,
    initial: usize,
) !Object {
    if (pack_len < 32 or pack_len > max_pack_bytes) return error.InvalidPack;
    const pack_end = std.math.cast(usize, pack_len - 20) orelse return error.Overflow;
    var chain: [max_delta_depth][]u8 = undefined;
    var depth: usize = 0;
    defer for (chain[0..depth]) |delta| allocator.free(delta);
    var offset = initial;
    var total: usize = 0;
    for (0..max_delta_depth) |_| {
        if (offset < 12 or offset >= pack_end) return error.InvalidPack;
        const decoded = try readPackEntryFromFile(allocator, io, file, index, pack_end, offset);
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
