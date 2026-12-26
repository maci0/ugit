// SPDX-License-Identifier: GPL-3.0-only
//! Bounded Git commit-graph v1 (SHA-1) reader for single and split chains.
const std = @import("std");
const objects = @import("objects.zig");

pub const max_layers: usize = 64;
pub const max_parents: usize = 128;
pub const max_chain_commits: u32 = 16_000_000;
const max_chunk_count: usize = 32;
const max_layer_bytes: u64 = 4 * 1024 * 1024 * 1024;
const max_chain_file_bytes: usize = 64 * 1024;
const graph_parent_none: u32 = 0x70000000;
const graph_edge_mask: u32 = 0x80000000;
const graph_index_mask: u32 = 0x7fffffff;
const search_buf_entries: usize = 400;
const page_size: usize = 4096;
const page_cache_slots: usize = 128;
const eager_mmap_max_bytes: u64 = 1024 * 1024;
const lazy_mmap_threshold: u32 = 2048;
const max_mmap_bytes: u64 = if (@sizeOf(usize) >= 8) 512 * 1024 * 1024 else 32 * 1024 * 1024;

inline fn readIntFast(comptime T: type, bytes: *const [@sizeOf(T)]u8, comptime endian: std.builtin.Endian) T {
    const vec: @Vector(@sizeOf(T), u8) = bytes.*;
    const v: T = @bitCast(vec);
    return if (@import("builtin").cpu.arch.endian() == endian) v else @byteSwap(v);
}

pub const CommitMeta = struct {
    tree: objects.Oid,
    parents: [max_parents]objects.Oid,
    parent_count: usize,
    committer_time: i64,
    generation: u32,
};

pub const FastCommit = struct {
    global_idx: u32,
    parents: [max_parents]u32,
    parent_count: usize,
    committer_time: i64,
    generation: u32,
};

const PageTag = struct {
    layer_idx: usize = 0,
    page_idx: u64 = 0,
    valid_len: usize = 0,
    valid: bool = false,
};

const Layer = struct {
    file: std.Io.File,
    file_len: u64,
    mmap: ?std.Io.File.MemoryMap = null,
    mmap_attempted: bool = false,
    read_count: u32 = 0,
    fanout: [256]u32,
    commit_count: u32,
    base_commit_count: u32,
    oidl_offset: u64,
    cdat_offset: u64,
    edge_offset: u64,
    edge_count: u32,
    has_edge: bool,

    fn maybeUpgradeMmap(self: *Layer, io: std.Io) void {
        if (self.mmap != null or self.mmap_attempted) return;
        self.read_count +|= 1;
        if (self.read_count < lazy_mmap_threshold) return;
        self.mmap_attempted = true;
        if (self.file_len > max_mmap_bytes) return;
        const len_usize = std.math.cast(usize, self.file_len) orelse return;
        const mm = self.file.createMemoryMap(io, .{
            .len = len_usize,
            .protection = .{ .read = true, .write = false },
            .populate = false,
        }) catch return;
        if (@import("builtin").os.tag == .linux) {
            _ = std.os.linux.madvise(mm.memory.ptr, mm.memory.len, std.os.linux.MADV.RANDOM);
        }
        self.mmap = mm;
    }
};

pub const Chain = struct {
    loaded: bool = false,
    total_commits: u32 = 0,
    layers: std.ArrayList(Layer) = .empty,
    pages: ?[]u8 = null,
    page_tags: [page_cache_slots]PageTag = @splat(.{}),

    pub const init: Chain = .{};

    /// Upgrades all loaded commit-graph layers to memory-mapped I/O immediately.
    pub fn ensureMmap(self: *Chain, io: std.Io) void {
        for (self.layers.items) |*layer| {
            if (layer.mmap == null and !layer.mmap_attempted) {
                layer.read_count = lazy_mmap_threshold;
                layer.maybeUpgradeMmap(io);
            }
        }
    }

    pub fn deinit(self: *Chain, allocator: std.mem.Allocator, io: std.Io) void {
        if (self.pages) |buf| {
            allocator.free(buf);
            self.pages = null;
        }
        self.page_tags = @splat(.{});
        for (self.layers.items) |*layer| {
            if (layer.mmap) |*mm| mm.destroy(io);
            layer.file.close(io);
        }
        self.layers.deinit(allocator);
        self.total_commits = 0;
        self.loaded = false;
    }

    pub fn invalidate(self: *Chain, allocator: std.mem.Allocator, io: std.Io) void {
        if (self.pages) |buf| {
            allocator.free(buf);
            self.pages = null;
        }
        self.page_tags = @splat(.{});
        for (self.layers.items) |*layer| {
            if (layer.mmap) |*mm| mm.destroy(io);
            layer.file.close(io);
        }
        self.layers.clearAndFree(allocator);
        self.total_commits = 0;
        self.loaded = false;
    }

    /// Reads `out.len` bytes from `layer_idx` at `offset`, using the layer's read-only
    /// memory mapping when available, otherwise direct positional reads (or page cache if allocated).
    pub fn readLayerCached(self: *Chain, io: std.Io, layer_idx: usize, offset: u64, out: []u8) !void {
        if (out.len == 0) return;
        if (layer_idx >= self.layers.items.len) return error.InvalidCommitGraph;
        const layer = &self.layers.items[layer_idx];

        if (layer.mmap) |mm| {
            const off_usize = std.math.cast(usize, offset) orelse return error.InvalidCommitGraph;
            if (off_usize > mm.memory.len or mm.memory.len - off_usize < out.len) {
                return error.InvalidCommitGraph;
            }
            objects.copyBytes(out, mm.memory[off_usize..][0..out.len]);
            return;
        }

        const pages = self.pages orelse {
            const got = try layer.file.readPositionalAll(io, out, offset);
            if (got != out.len) return error.InvalidCommitGraph;
            return;
        };
        if (out.len > page_size) {
            const got = try layer.file.readPositionalAll(io, out, offset);
            if (got != out.len) return error.InvalidCommitGraph;
            return;
        }

        var written: usize = 0;
        while (written < out.len) {
            const cur_off = try std.math.add(u64, offset, @as(u64, written));
            const page_idx = cur_off / page_size;
            const in_page = std.math.cast(usize, cur_off % page_size) orelse return error.InvalidCommitGraph;
            const hash_val: u64 = page_idx ^ (@as(u64, layer_idx) *% 31);
            const slot = std.math.cast(usize, hash_val & (page_cache_slots - 1)) orelse return error.InvalidCommitGraph;
            const slot_buf = pages[slot * page_size ..][0..page_size];
            const tag = &self.page_tags[slot];

            if (!tag.valid or tag.layer_idx != layer_idx or tag.page_idx != page_idx) {
                const page_off = try std.math.mul(u64, page_idx, page_size);
                const got = try layer.file.readPositionalAll(io, slot_buf, page_off);
                tag.* = .{
                    .layer_idx = layer_idx,
                    .page_idx = page_idx,
                    .valid_len = got,
                    .valid = true,
                };
            }

            const avail_in_page = page_size - in_page;
            const need = @min(out.len - written, avail_in_page);
            if (in_page >= tag.valid_len or need > tag.valid_len - in_page) {
                return error.InvalidCommitGraph;
            }
            objects.copyBytes(out[written..][0..need], slot_buf[in_page..][0..need]);
            written += need;
        }
    }

    /// Looks up `oid` across loaded commit-graph layers (newest to oldest) and returns
    /// its global commit index, loading the chain lazily if needed.
    pub fn lookupIndex(
        self: *Chain,
        allocator: std.mem.Allocator,
        io: std.Io,
        common: std.Io.Dir,
        oid: objects.Oid,
    ) error{OutOfMemory}!?u32 {
        if (!self.loaded) {
            try self.load(allocator, io, common);
        }
        if (self.layers.items.len == 0) return null;

        var rev = self.layers.items.len;
        while (rev > 0) {
            rev -= 1;
            const maybe_local = self.findInLayer(io, rev, oid) catch return null;
            if (maybe_local) |local_idx| {
                return std.math.add(u32, self.layers.items[rev].base_commit_count, local_idx) catch return null;
            }
        }
        return null;
    }

    /// Reads only the 36-byte `CDAT` entry (and `EDGE` for octopus merges) for `global_idx`
    /// into `out` without zeroing unused parent slots. Only `out.parents[0..out.parent_count]`
    /// are initialized when this returns `true`.
    pub fn loadFastInto(self: *Chain, io: std.Io, global_idx: u32, out: *FastCommit) !bool {
        const loc = self.locateGlobalIndex(global_idx) orelse return false;
        const layer = &self.layers.items[loc.layer_idx];
        if (loc.local_idx >= layer.commit_count) return false;

        if (layer.mmap == null) layer.maybeUpgradeMmap(io);

        const entry_offset = @as(u64, loc.local_idx) * 36;
        const pos = try std.math.add(u64, layer.cdat_offset, entry_offset);

        var cdat_stack: [36]u8 = undefined;
        const cdat: *const [36]u8 = if (layer.mmap) |mm| blk: {
            const off_usize = std.math.cast(usize, pos) orelse return error.InvalidCommitGraph;
            if (off_usize > mm.memory.len or mm.memory.len - off_usize < 36) {
                return error.InvalidCommitGraph;
            }
            break :blk mm.memory[off_usize..][0..36];
        } else blk: {
            const got = try layer.file.readPositionalAll(io, &cdat_stack, pos);
            if (got != cdat_stack.len) return error.InvalidCommitGraph;
            break :blk &cdat_stack;
        };

        out.global_idx = global_idx;
        out.parent_count = 0;

        const p1 = readIntFast(u32, cdat[20..24], .big);
        const p2 = readIntFast(u32, cdat[24..28], .big);
        const gen_and_time = readIntFast(u64, cdat[28..36], .big);
        out.generation = @truncate(gen_and_time >> 34);
        out.committer_time = std.math.cast(i64, gen_and_time & 0x3ffffffff) orelse return error.InvalidCommitGraph;

        if (p1 == graph_parent_none) {
            return true;
        }
        if (p1 >= self.total_commits) return error.InvalidCommitGraph;
        out.parents[0] = p1;
        out.parent_count = 1;

        if (p2 == graph_parent_none) {
            return true;
        }
        if ((p2 & graph_edge_mask) == 0) {
            if (p2 >= self.total_commits) return error.InvalidCommitGraph;
            out.parents[1] = p2;
            out.parent_count = 2;
            return true;
        }

        if (!layer.has_edge) return error.InvalidCommitGraph;
        const edge_start = p2 & graph_index_mask;
        if (edge_start >= layer.edge_count) return error.InvalidCommitGraph;
        const max_extra: usize = max_parents - 1;
        const available: usize = layer.edge_count - edge_start;
        const to_read: usize = @min(available, max_extra);
        const byte_len: usize = to_read * 4;
        const edge_byte_offset = @as(u64, edge_start) * 4;
        const edge_pos = try std.math.add(u64, layer.edge_offset, edge_byte_offset);

        var edge_stack: [max_extra * 4]u8 = undefined;
        const edge_bytes: []const u8 = if (layer.mmap) |mm| blk: {
            const off_usize = std.math.cast(usize, edge_pos) orelse return error.InvalidCommitGraph;
            if (off_usize > mm.memory.len or mm.memory.len - off_usize < byte_len) {
                return error.InvalidCommitGraph;
            }
            break :blk mm.memory[off_usize..][0..byte_len];
        } else blk: {
            const got = try layer.file.readPositionalAll(io, edge_stack[0..byte_len], edge_pos);
            if (got != byte_len) return error.InvalidCommitGraph;
            break :blk edge_stack[0..byte_len];
        };

        var terminated = false;
        for (0..to_read) |i| {
            const val = readIntFast(u32, edge_bytes[i * 4 ..][0..4], .big);
            const parent_idx = val & graph_index_mask;
            if (parent_idx >= self.total_commits) return error.InvalidCommitGraph;
            out.parents[out.parent_count] = parent_idx;
            out.parent_count += 1;
            if ((val & graph_edge_mask) != 0) {
                terminated = true;
                break;
            }
        }
        if (!terminated) return error.TooManyParents;
        return true;
    }

    /// Reads only the 36-byte `CDAT` entry (and `EDGE` for octopus merges) for `global_idx`,
    /// returning direct `u32` parent indices without touching `OIDL`.
    pub fn loadFast(self: *Chain, io: std.Io, global_idx: u32) !?FastCommit {
        var fc: FastCommit = .{
            .global_idx = global_idx,
            .parents = @splat(0),
            .parent_count = 0,
            .committer_time = 0,
            .generation = 0,
        };
        if (!try self.loadFastInto(io, global_idx, &fc)) return null;
        return fc;
    }

    /// Reads the 20-byte OID from `OIDL` at `global_idx`, or `null` if out of range.
    pub fn oidAt(self: *Chain, io: std.Io, global_idx: u32) !?objects.Oid {
        const loc = self.locateGlobalIndex(global_idx) orelse return null;
        const layer = &self.layers.items[loc.layer_idx];
        const entry_offset = @as(u64, loc.local_idx) * 20;
        const pos = try std.math.add(u64, layer.oidl_offset, entry_offset);
        if (layer.mmap) |mm| {
            const off_usize = std.math.cast(usize, pos) orelse return error.InvalidCommitGraph;
            if (off_usize > mm.memory.len or mm.memory.len - off_usize < 20) {
                return error.InvalidCommitGraph;
            }
            return mm.memory[off_usize..][0..20].*;
        }
        var oid: objects.Oid = undefined;
        const got = try layer.file.readPositionalAll(io, &oid, pos);
        if (got != oid.len) return error.InvalidCommitGraph;
        return oid;
    }

    /// Reads the 20-byte root tree OID from `CDAT[0..20]` at `global_idx`, or `null` if out of range.
    pub fn treeOidAt(self: *Chain, io: std.Io, global_idx: u32) !?objects.Oid {
        const loc = self.locateGlobalIndex(global_idx) orelse return null;
        const layer = &self.layers.items[loc.layer_idx];
        if (layer.mmap == null) layer.maybeUpgradeMmap(io);
        const entry_offset = @as(u64, loc.local_idx) * 36;
        const pos = try std.math.add(u64, layer.cdat_offset, entry_offset);
        if (layer.mmap) |mm| {
            const off_usize = std.math.cast(usize, pos) orelse return error.InvalidCommitGraph;
            if (off_usize > mm.memory.len or mm.memory.len - off_usize < 20) {
                return error.InvalidCommitGraph;
            }
            return mm.memory[off_usize..][0..20].*;
        }
        var oid: objects.Oid = undefined;
        const got = try layer.file.readPositionalAll(io, &oid, pos);
        if (got != oid.len) return error.InvalidCommitGraph;
        return oid;
    }

    /// Looks up `oid` across loaded commit-graph layers (newest to oldest).
    /// Returns `null` when no commit-graph exists, the commit is absent, or the
    /// commit-graph is unsupported/corrupt so callers fall back cleanly to object reads.
    pub fn lookup(
        self: *Chain,
        allocator: std.mem.Allocator,
        io: std.Io,
        common: std.Io.Dir,
        oid: objects.Oid,
    ) error{OutOfMemory}!?CommitMeta {
        if (!self.loaded) {
            try self.load(allocator, io, common);
        }
        if (self.layers.items.len == 0) return null;

        var rev = self.layers.items.len;
        while (rev > 0) {
            rev -= 1;
            const maybe_local = self.findInLayer(io, rev, oid) catch return null;
            if (maybe_local) |local_idx| {
                return self.readCommitMeta(io, rev, local_idx) catch return null;
            }
        }
        return null;
    }

    /// Reads commit metadata by global chain index without OID binary search.
    pub fn lookupByGlobalIndex(self: *Chain, io: std.Io, global_idx: u32) !CommitMeta {
        const loc = self.locateGlobalIndex(global_idx) orelse return error.InvalidCommitGraph;
        return self.readCommitMeta(io, loc.layer_idx, loc.local_idx);
    }

    fn ensurePageCache(self: *Chain, allocator: std.mem.Allocator) void {
        if (self.pages != null or self.layers.items.len == 0) return;
        var needs_cache = false;
        for (self.layers.items) |layer| {
            if (layer.mmap == null and layer.mmap_attempted) {
                needs_cache = true;
                break;
            }
        }
        if (!needs_cache) return;
        self.pages = allocator.alloc(u8, page_cache_slots * page_size) catch null;
        self.page_tags = @splat(.{});
    }

    fn load(self: *Chain, allocator: std.mem.Allocator, io: std.Io, common: std.Io.Dir) error{OutOfMemory}!void {
        self.loaded = true;
        const chain_bytes = common.readFileAlloc(
            io,
            "objects/info/commit-graphs/commit-graph-chain",
            allocator,
            .limited(max_chain_file_bytes),
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound, error.NotDir => {
                var layer = openLayer(io, common, "objects/info/commit-graph", 0, 0) catch return;
                self.layers.append(allocator, layer) catch |append_err| {
                    if (layer.mmap) |*mm| mm.destroy(io);
                    layer.file.close(io);
                    return append_err;
                };
                self.total_commits = layer.commit_count;
                self.ensurePageCache(allocator);
                return;
            },
            else => return,
        };
        defer allocator.free(chain_bytes);

        var base_commits: u32 = 0;
        var layer_count: usize = 0;
        var lines = std.mem.splitScalar(u8, chain_bytes, '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trimEnd(u8, raw_line, "\r");
            if (line.len == 0) continue;
            if (layer_count >= max_layers or line.len != 40) {
                self.resetLayers(io);
                return;
            }
            _ = objects.parseOid(line) catch {
                self.resetLayers(io);
                return;
            };
            var path_buf: [128]u8 = undefined;
            const path = std.mem.print(
                &path_buf,
                "objects/info/commit-graphs/graph-{s}.graph",
                .{line},
            ) catch {
                self.resetLayers(io);
                return;
            };
            const expected_bases = std.math.cast(u8, layer_count) orelse {
                self.resetLayers(io);
                return;
            };
            var layer = openLayer(io, common, path, expected_bases, base_commits) catch {
                self.resetLayers(io);
                return;
            };
            self.layers.append(allocator, layer) catch |append_err| {
                if (layer.mmap) |*mm| mm.destroy(io);
                layer.file.close(io);
                self.resetLayers(io);
                return append_err;
            };
            base_commits = std.math.add(u32, base_commits, layer.commit_count) catch {
                self.resetLayers(io);
                return;
            };
            layer_count += 1;
        }
        self.total_commits = base_commits;
        self.ensurePageCache(allocator);
    }

    fn resetLayers(self: *Chain, io: std.Io) void {
        self.page_tags = @splat(.{});
        for (self.layers.items) |*layer| {
            if (layer.mmap) |*mm| mm.destroy(io);
            layer.file.close(io);
        }
        self.layers.clearRetainingCapacity();
        self.total_commits = 0;
    }

    inline fn locateGlobalIndex(self: *const Chain, global_idx: u32) ?struct { layer_idx: usize, local_idx: u32 } {
        if (global_idx >= self.total_commits) return null;
        if (self.layers.items.len == 1) {
            return .{ .layer_idx = 0, .local_idx = global_idx };
        }
        for (self.layers.items, 0..) |layer, i| {
            if (global_idx >= layer.base_commit_count and (global_idx - layer.base_commit_count) < layer.commit_count) {
                return .{
                    .layer_idx = i,
                    .local_idx = global_idx - layer.base_commit_count,
                };
            }
        }
        return null;
    }

    fn oidAtGlobalIndex(self: *Chain, io: std.Io, global_idx: u32) !objects.Oid {
        return (try self.oidAt(io, global_idx)) orelse error.InvalidCommitGraph;
    }

    fn readCommitMeta(self: *Chain, io: std.Io, layer_idx: usize, local_idx: u32) !CommitMeta {
        const layer = &self.layers.items[layer_idx];
        if (local_idx >= layer.commit_count) return error.InvalidCommitGraph;
        const entry_offset = @as(u64, local_idx) * 36;
        const pos = try std.math.add(u64, layer.cdat_offset, entry_offset);
        var cdat: [36]u8 = undefined;
        try self.readLayerCached(io, layer_idx, pos, &cdat);

        var meta: CommitMeta = .{
            .tree = cdat[0..20].*,
            .parents = @splat(@splat(0)),
            .parent_count = 0,
            .committer_time = 0,
            .generation = 0,
        };

        const p1 = readIntFast(u32, cdat[20..24], .big);
        const p2 = readIntFast(u32, cdat[24..28], .big);
        const gen_and_time = readIntFast(u64, cdat[28..36], .big);
        meta.generation = @truncate(gen_and_time >> 34);
        meta.committer_time = std.math.cast(i64, gen_and_time & 0x3ffffffff) orelse return error.InvalidCommitGraph;

        if (p1 == graph_parent_none) {
            return meta;
        }
        meta.parents[0] = try self.oidAtGlobalIndex(io, p1);
        meta.parent_count = 1;

        if (p2 == graph_parent_none) {
            return meta;
        }
        if ((p2 & graph_edge_mask) == 0) {
            meta.parents[1] = try self.oidAtGlobalIndex(io, p2);
            meta.parent_count = 2;
            return meta;
        }

        if (!layer.has_edge) return error.InvalidCommitGraph;
        const edge_start = p2 & graph_index_mask;
        if (edge_start >= layer.edge_count) return error.InvalidCommitGraph;
        const max_extra: usize = max_parents - 1;
        const available: usize = layer.edge_count - edge_start;
        const to_read: usize = @min(available, max_extra);
        var edge_buf: [max_extra * 4]u8 = undefined;
        const byte_len: usize = to_read * 4;
        const edge_byte_offset = @as(u64, edge_start) * 4;
        const edge_pos = try std.math.add(u64, layer.edge_offset, edge_byte_offset);
        try self.readLayerCached(io, layer_idx, edge_pos, edge_buf[0..byte_len]);

        var terminated = false;
        for (0..to_read) |i| {
            const val = readIntFast(u32, edge_buf[i * 4 ..][0..4], .big);
            const parent_idx = val & graph_index_mask;
            meta.parents[meta.parent_count] = try self.oidAtGlobalIndex(io, parent_idx);
            meta.parent_count += 1;
            if ((val & graph_edge_mask) != 0) {
                terminated = true;
                break;
            }
        }
        if (!terminated) return error.TooManyParents;
        return meta;
    }

    fn findInLayer(self: *Chain, io: std.Io, layer_idx: usize, oid: objects.Oid) !?u32 {
        const layer = &self.layers.items[layer_idx];
        if (layer.commit_count == 0) return null;
        const first_byte: usize = oid[0];
        var low: usize = if (first_byte == 0) 0 else layer.fanout[first_byte - 1];
        var high: usize = layer.fanout[first_byte];
        if (low >= high) return null;

        if (layer.mmap) |mm| {
            const oidl_off = std.math.cast(usize, layer.oidl_offset) orelse return error.InvalidCommitGraph;
            const oidl_bytes = try std.math.mul(usize, @as(usize, layer.commit_count), 20);
            if (oidl_off > mm.memory.len or mm.memory.len - oidl_off < oidl_bytes) {
                return error.InvalidCommitGraph;
            }
            const oidl = mm.memory[oidl_off..][0..oidl_bytes];
            if (high - low > 8) {
                const span_u64: u64 = high - low;
                const key: u64 = readIntFast(u32, oid[1..5], .big);
                const prod = try std.math.mul(u64, span_u64, key);
                const rel_est = std.math.cast(usize, prod >> 32) orelse 0;
                const est = @min(low + rel_est, high - 1);
                switch (std.mem.order(u8, oidl[est * 20 ..][0..20], &oid)) {
                    .eq => return std.math.cast(u32, est) orelse error.InvalidCommitGraph,
                    .lt => low = est + 1,
                    .gt => high = est,
                }
            }
            while (low < high) {
                const mid = low + ((high - low) / 2);
                switch (std.mem.order(u8, oidl[mid * 20 ..][0..20], &oid)) {
                    .eq => return std.math.cast(u32, mid) orelse error.InvalidCommitGraph,
                    .lt => low = mid + 1,
                    .gt => high = mid,
                }
            }
            return null;
        }

        if (high - low > search_buf_entries) {
            const span_u64: u64 = high - low;
            const key: u64 = readIntFast(u32, oid[1..5], .big);
            const prod = try std.math.mul(u64, span_u64, key);
            const rel_est = std.math.cast(usize, prod >> 32) orelse 0;
            const est = @min(low + rel_est, high - 1);
            const est_off = try std.math.mul(u64, @as(u64, est), 20);
            const est_pos = try std.math.add(u64, layer.oidl_offset, est_off);
            var probe: objects.Oid = undefined;
            try self.readLayerCached(io, layer_idx, est_pos, &probe);
            switch (std.mem.order(u8, &probe, &oid)) {
                .eq => return std.math.cast(u32, est) orelse error.InvalidCommitGraph,
                .lt => {
                    low = est + 1;
                    if (low < high) {
                        const near_hi = @min(low + 192, high - 1);
                        const near_off = try std.math.mul(u64, @as(u64, near_hi), 20);
                        const near_pos = try std.math.add(u64, layer.oidl_offset, near_off);
                        var near_probe: objects.Oid = undefined;
                        try self.readLayerCached(io, layer_idx, near_pos, &near_probe);
                        switch (std.mem.order(u8, &near_probe, &oid)) {
                            .eq => return std.math.cast(u32, near_hi) orelse error.InvalidCommitGraph,
                            .gt => high = near_hi,
                            .lt => low = near_hi + 1,
                        }
                    }
                },
                .gt => {
                    high = est;
                    if (low < high) {
                        const near_lo = if (high - low > 192) high - 192 else low;
                        const near_off = try std.math.mul(u64, @as(u64, near_lo), 20);
                        const near_pos = try std.math.add(u64, layer.oidl_offset, near_off);
                        var near_probe: objects.Oid = undefined;
                        try self.readLayerCached(io, layer_idx, near_pos, &near_probe);
                        switch (std.mem.order(u8, &near_probe, &oid)) {
                            .eq => return std.math.cast(u32, near_lo) orelse error.InvalidCommitGraph,
                            .lt => low = near_lo + 1,
                            .gt => high = near_lo,
                        }
                    }
                },
            }
        }

        while (high - low > search_buf_entries) {
            const mid = low + ((high - low) / 2);
            const offset = try std.math.mul(u64, @as(u64, mid), 20);
            const pos = try std.math.add(u64, layer.oidl_offset, offset);
            var probe: objects.Oid = undefined;
            try self.readLayerCached(io, layer_idx, pos, &probe);
            switch (std.mem.order(u8, &probe, &oid)) {
                .eq => return std.math.cast(u32, mid) orelse error.InvalidCommitGraph,
                .lt => low = mid + 1,
                .gt => high = mid,
            }
        }

        if (low >= high) return null;
        const span = high - low;
        var buf: [search_buf_entries * 20]u8 = undefined;
        const byte_len = span * 20;
        const start_offset = try std.math.mul(u64, @as(u64, low), 20);
        const start_pos = try std.math.add(u64, layer.oidl_offset, start_offset);
        try self.readLayerCached(io, layer_idx, start_pos, buf[0..byte_len]);

        var lo: usize = 0;
        var hi: usize = span;
        while (lo < hi) {
            const mid = lo + ((hi - lo) / 2);
            switch (std.mem.order(u8, buf[mid * 20 ..][0..20], &oid)) {
                .eq => return std.math.cast(u32, low + mid) orelse error.InvalidCommitGraph,
                .lt => lo = mid + 1,
                .gt => hi = mid,
            }
        }
        return null;
    }
};

fn openLayer(
    io: std.Io,
    common: std.Io.Dir,
    path: []const u8,
    expected_base_count: u8,
    base_commit_count: u32,
) !Layer {
    const file = try common.openFile(io, path, .{});
    errdefer file.close(io);

    const stat = try file.stat(io);
    const file_len = stat.size;
    if (file_len < 8 + (4 * 12) + 20 or file_len > max_layer_bytes) return error.InvalidCommitGraph;

    var header: [8]u8 = undefined;
    const header_got = try file.readPositionalAll(io, &header, 0);
    if (header_got != header.len) return error.InvalidCommitGraph;

    if (!std.mem.eql(u8, header[0..4], "CGPH")) return error.InvalidCommitGraph;
    if (header[4] != 1 or header[5] != 1) return error.UnsupportedCommitGraph;
    const chunk_count: usize = header[6];
    if (chunk_count < 3 or chunk_count > max_chunk_count) return error.InvalidCommitGraph;
    if (header[7] != expected_base_count) return error.InvalidCommitGraph;

    const table_entries = chunk_count + 1;
    const table_len = table_entries * 12;
    const table_end: u64 = 8 + @as(u64, table_len);
    if (file_len < table_end + 20) return error.InvalidCommitGraph;
    const data_end = file_len - 20;

    var table_buf: [(max_chunk_count + 1) * 12]u8 = undefined;
    const table_got = try file.readPositionalAll(io, table_buf[0..table_len], 8);
    if (table_got != table_len) return error.InvalidCommitGraph;

    var oidf_offset: ?u64 = null;
    var oidl_offset: ?u64 = null;
    var oidl_len: u64 = 0;
    var cdat_offset: ?u64 = null;
    var cdat_len: u64 = 0;
    var edge_offset: u64 = 0;
    var edge_count: u32 = 0;
    var has_edge = false;

    for (0..chunk_count) |k| {
        const entry = table_buf[k * 12 ..][0..12];
        const next_entry = table_buf[(k + 1) * 12 ..][0..12];
        const start = readIntFast(u64, entry[4..12], .big);
        const end = readIntFast(u64, next_entry[4..12], .big);
        if (start < table_end or end < start or end > data_end) return error.InvalidCommitGraph;
        const chunk_len = end - start;

        const id = entry[0..4];
        if (std.mem.eql(u8, id, "OIDF")) {
            if (oidf_offset != null or chunk_len != 1024) return error.InvalidCommitGraph;
            oidf_offset = start;
        } else if (std.mem.eql(u8, id, "OIDL")) {
            if (oidl_offset != null) return error.InvalidCommitGraph;
            oidl_offset = start;
            oidl_len = chunk_len;
        } else if (std.mem.eql(u8, id, "CDAT")) {
            if (cdat_offset != null) return error.InvalidCommitGraph;
            cdat_offset = start;
            cdat_len = chunk_len;
        } else if (std.mem.eql(u8, id, "EDGE")) {
            if (has_edge or (chunk_len % 4) != 0) return error.InvalidCommitGraph;
            edge_offset = start;
            edge_count = std.math.cast(u32, chunk_len / 4) orelse return error.InvalidCommitGraph;
            has_edge = true;
        }
    }

    const oidf_pos = oidf_offset orelse return error.InvalidCommitGraph;
    const oidl_pos = oidl_offset orelse return error.InvalidCommitGraph;
    const cdat_pos = cdat_offset orelse return error.InvalidCommitGraph;

    var oidf_buf: [1024]u8 = undefined;
    const oidf_got = try file.readPositionalAll(io, &oidf_buf, oidf_pos);
    if (oidf_got != oidf_buf.len) return error.InvalidCommitGraph;

    var fanout: [256]u32 = @splat(0);
    var prev: u32 = 0;
    for (0..256) |i| {
        const val = readIntFast(u32, oidf_buf[i * 4 ..][0..4], .big);
        if (val < prev) return error.InvalidCommitGraph;
        prev = val;
        fanout[i] = val;
    }

    const commit_count = prev;
    const total = try std.math.add(u32, base_commit_count, commit_count);
    if (total > max_chain_commits) return error.InvalidCommitGraph;

    const expected_oidl = try std.math.mul(u64, @as(u64, commit_count), 20);
    const expected_cdat = try std.math.mul(u64, @as(u64, commit_count), 36);
    if (oidl_len != expected_oidl or cdat_len != expected_cdat) return error.InvalidCommitGraph;

    const eager_mmap = file_len <= eager_mmap_max_bytes and file_len <= max_mmap_bytes;
    const mmap: ?std.Io.File.MemoryMap = if (eager_mmap) blk: {
        const len_usize = std.math.cast(usize, file_len) orelse break :blk null;
        const mm = file.createMemoryMap(io, .{
            .len = len_usize,
            .protection = .{ .read = true, .write = false },
            .populate = false,
        }) catch break :blk null;
        if (@import("builtin").os.tag == .linux) {
            _ = std.os.linux.madvise(mm.memory.ptr, mm.memory.len, std.os.linux.MADV.RANDOM);
        }
        break :blk mm;
    } else null;

    return .{
        .file = file,
        .file_len = file_len,
        .mmap = mmap,
        .mmap_attempted = eager_mmap or file_len > max_mmap_bytes,
        .fanout = fanout,
        .commit_count = commit_count,
        .base_commit_count = base_commit_count,
        .oidl_offset = oidl_pos,
        .cdat_offset = cdat_pos,
        .edge_offset = edge_offset,
        .edge_count = edge_count,
        .has_edge = has_edge,
    };
}

fn writeTestCommitGraph(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    rel_path: []const u8,
    base_graph_count: u8,
    oids: []const objects.Oid,
    trees: []const objects.Oid,
    p1s: []const u32,
    p2s: []const u32,
    gens: []const u32,
    times: []const u64,
    edges: []const u32,
) !void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    const has_edges = edges.len > 0;
    const chunk_count: u8 = if (has_edges) 4 else 3;
    const table_end: u64 = 8 + (@as(u64, chunk_count) + 1) * 12;
    const oidf_off = table_end;
    const oidl_off = oidf_off + 1024;
    const cdat_off = oidl_off + (@as(u64, oids.len) * 20);
    const edge_off = cdat_off + (@as(u64, oids.len) * 36);
    const end_off = edge_off + (@as(u64, edges.len) * 4);

    // Header
    try out.writer.writeAll("CGPH");
    try out.writer.writeByte(1);
    try out.writer.writeByte(1);
    try out.writer.writeByte(chunk_count);
    try out.writer.writeByte(base_graph_count);

    // Chunk lookup table
    try out.writer.writeAll("OIDF");
    try out.writer.writeInt(u64, oidf_off, .big);
    try out.writer.writeAll("OIDL");
    try out.writer.writeInt(u64, oidl_off, .big);
    try out.writer.writeAll("CDAT");
    try out.writer.writeInt(u64, cdat_off, .big);
    if (has_edges) {
        try out.writer.writeAll("EDGE");
        try out.writer.writeInt(u64, edge_off, .big);
    }
    try out.writer.writeAll(&.{ 0, 0, 0, 0 });
    try out.writer.writeInt(u64, end_off, .big);

    // OIDF
    var fanout: [256]u32 = @splat(0);
    for (oids) |oid| {
        for (oid[0]..256) |b| {
            fanout[b] += 1;
        }
    }
    for (fanout) |count| {
        try out.writer.writeInt(u32, count, .big);
    }

    // OIDL
    for (oids) |oid| {
        try out.writer.writeAll(&oid);
    }

    // CDAT
    for (0..oids.len) |i| {
        try out.writer.writeAll(&trees[i]);
        try out.writer.writeInt(u32, p1s[i], .big);
        try out.writer.writeInt(u32, p2s[i], .big);
        const packed_gen_time: u64 = (@as(u64, gens[i]) << 34) | (times[i] & 0x3ffffffff);
        try out.writer.writeInt(u64, packed_gen_time, .big);
    }

    // EDGE
    for (edges) |e| {
        try out.writer.writeInt(u32, e, .big);
    }

    // Trailing SHA-1 checksum
    var sha = std.crypto.hash.Sha1.init(.{});
    sha.update(out.written());
    const digest = sha.finalResult();
    try out.writer.writeAll(&digest);

    try dir.writeFile(io, .{ .sub_path = rel_path, .data = out.written() });
}

test "commit-graph reader decodes root, child, merge, and octopus commits" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "objects/info");

    // Sorted OIDs (index 0 = root, 1 = child_a, 2 = child_b, 3 = octopus_merge)
    const oid0: objects.Oid = .{ 0x10, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
    const oid1: objects.Oid = .{ 0x20, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2 };
    const oid2: objects.Oid = .{ 0x30, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3 };
    const oid3: objects.Oid = .{ 0x40, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 4 };
    const missing: objects.Oid = .{ 0x25, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 9 };

    const tree0: objects.Oid = @splat(0xa0);
    const tree1: objects.Oid = @splat(0xa1);
    const tree2: objects.Oid = @splat(0xa2);
    const tree3: objects.Oid = @splat(0xa3);

    try writeTestCommitGraph(
        allocator,
        io,
        tmp.dir,
        "objects/info/commit-graph",
        0,
        &.{ oid0, oid1, oid2, oid3 },
        &.{ tree0, tree1, tree2, tree3 },
        &.{ graph_parent_none, 0, 0, 1 },
        &.{ graph_parent_none, graph_parent_none, 1, graph_edge_mask | 0 },
        &.{ 1, 2, 3, 4 },
        &.{ 1700000100, 1700000200, 1700000300, 1700000400 },
        &.{ 2, graph_edge_mask | 0 },
    );

    var chain: Chain = .init;
    defer chain.deinit(allocator, io);

    const m0 = (try chain.lookup(allocator, io, tmp.dir, oid0)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(tree0, m0.tree);
    try std.testing.expectEqual(@as(usize, 0), m0.parent_count);
    try std.testing.expectEqual(@as(i64, 1700000100), m0.committer_time);
    try std.testing.expectEqual(@as(u32, 1), m0.generation);

    const m1 = (try chain.lookup(allocator, io, tmp.dir, oid1)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(tree1, m1.tree);
    try std.testing.expectEqual(@as(usize, 1), m1.parent_count);
    try std.testing.expectEqual(oid0, m1.parents[0]);
    try std.testing.expectEqual(@as(i64, 1700000200), m1.committer_time);
    try std.testing.expectEqual(@as(u32, 2), m1.generation);

    const m2 = (try chain.lookup(allocator, io, tmp.dir, oid2)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(tree2, m2.tree);
    try std.testing.expectEqual(@as(usize, 2), m2.parent_count);
    try std.testing.expectEqual(oid0, m2.parents[0]);
    try std.testing.expectEqual(oid1, m2.parents[1]);
    try std.testing.expectEqual(@as(i64, 1700000300), m2.committer_time);
    try std.testing.expectEqual(@as(u32, 3), m2.generation);

    const m3 = (try chain.lookup(allocator, io, tmp.dir, oid3)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(tree3, m3.tree);
    try std.testing.expectEqual(@as(usize, 3), m3.parent_count);
    try std.testing.expectEqual(oid1, m3.parents[0]);
    try std.testing.expectEqual(oid2, m3.parents[1]);
    try std.testing.expectEqual(oid0, m3.parents[2]);
    try std.testing.expectEqual(@as(i64, 1700000400), m3.committer_time);
    try std.testing.expectEqual(@as(u32, 4), m3.generation);

    const by_idx = try chain.lookupByGlobalIndex(io, 2);
    try std.testing.expectEqual(tree2, by_idx.tree);
    try std.testing.expectEqual(@as(usize, 2), by_idx.parent_count);

    try std.testing.expectEqual(@as(?CommitMeta, null), try chain.lookup(allocator, io, tmp.dir, missing));
}

test "split commit-graph chain resolves cross-layer parent indices" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "objects/info/commit-graphs");

    const h0 = "1111111111111111111111111111111111111111";
    const h1 = "2222222222222222222222222222222222222222";
    try tmp.dir.writeFile(io, .{
        .sub_path = "objects/info/commit-graphs/commit-graph-chain",
        .data = h0 ++ "\n" ++ h1 ++ "\n",
    });

    const oid0: objects.Oid = @splat(0x11);
    const oid1: objects.Oid = @splat(0x22);
    const tree0: objects.Oid = @splat(0xb0);
    const tree1: objects.Oid = @splat(0xb1);

    try writeTestCommitGraph(
        allocator,
        io,
        tmp.dir,
        "objects/info/commit-graphs/graph-" ++ h0 ++ ".graph",
        0,
        &.{oid0},
        &.{tree0},
        &.{graph_parent_none},
        &.{graph_parent_none},
        &.{1},
        &.{1000},
        &.{},
    );
    try writeTestCommitGraph(
        allocator,
        io,
        tmp.dir,
        "objects/info/commit-graphs/graph-" ++ h1 ++ ".graph",
        1,
        &.{oid1},
        &.{tree1},
        &.{0},
        &.{graph_parent_none},
        &.{2},
        &.{2000},
        &.{},
    );

    var chain: Chain = .init;
    defer chain.deinit(allocator, io);

    const m1 = (try chain.lookup(allocator, io, tmp.dir, oid1)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(tree1, m1.tree);
    try std.testing.expectEqual(@as(usize, 1), m1.parent_count);
    try std.testing.expectEqual(oid0, m1.parents[0]);
    try std.testing.expectEqual(@as(u32, 2), m1.generation);
    try std.testing.expectEqual(@as(i64, 2000), m1.committer_time);
}

test "commit-graph gracefully falls back to null when absent or corrupt" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const oid: objects.Oid = @splat(0x42);

    var chain: Chain = .init;
    defer chain.deinit(allocator, io);
    try std.testing.expectEqual(@as(?CommitMeta, null), try chain.lookup(allocator, io, tmp.dir, oid));

    try tmp.dir.createDirPath(io, "objects/info");
    try tmp.dir.writeFile(io, .{ .sub_path = "objects/info/commit-graph", .data = "NOT_A_CGPH" });
    chain.invalidate(allocator, io);
    try std.testing.expectEqual(@as(?CommitMeta, null), try chain.lookup(allocator, io, tmp.dir, oid));
}

test "commit-graph lookupIndex, loadFast, oidAt, and cross-page cache reads" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "objects/info");

    // 160 commits => OIDF (1024) + OIDL (3200) + CDAT (5760) > 10 KiB, crossing multiple 4 KiB pages.
    const count: usize = 160;
    var oids: [count]objects.Oid = @splat(@splat(0));
    var trees: [count]objects.Oid = @splat(@splat(0));
    var p1s: [count]u32 = @splat(0);
    var p2s: [count]u32 = @splat(0);
    var gens: [count]u32 = @splat(0);
    var times: [count]u64 = @splat(0);

    for (0..count) |i| {
        const idx_u32 = std.math.cast(u32, i) orelse return error.TestUnexpectedResult;
        oids[i] = @splat(0);
        oids[i][0] = @truncate(i);
        oids[i][19] = 1;
        trees[i] = @splat(@truncate(i));
        p1s[i] = if (i == 0) graph_parent_none else idx_u32 - 1;
        p2s[i] = if (i == count - 1) (graph_edge_mask | 0) else graph_parent_none;
        gens[i] = idx_u32 + 1;
        times[i] = 1700000000 + @as(u64, i) * 10;
    }

    try writeTestCommitGraph(
        allocator,
        io,
        tmp.dir,
        "objects/info/commit-graph",
        0,
        &oids,
        &trees,
        &p1s,
        &p2s,
        &gens,
        &times,
        &.{ 10, graph_edge_mask | 2 },
    );

    var chain: Chain = .init;
    defer chain.deinit(allocator, io);

    const tip_idx = (try chain.lookupIndex(allocator, io, tmp.dir, oids[count - 1])) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, count - 1), tip_idx);
    try std.testing.expect(chain.layers.items[0].mmap != null or chain.pages != null);
    // Also exercise the page-cache fallback path explicitly.
    if (chain.layers.items[0].mmap) |*mm| {
        mm.destroy(io);
        chain.layers.items[0].mmap = null;
        chain.ensurePageCache(allocator);
    }
    try std.testing.expect(chain.pages != null);

    // Walk backwards purely via loadFast across page boundaries and verify octopus parents on tip.
    const tip_fc = (try chain.loadFast(io, tip_idx)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 3), tip_fc.parent_count);
    try std.testing.expectEqual(@as(u32, count - 2), tip_fc.parents[0]);
    try std.testing.expectEqual(@as(u32, 10), tip_fc.parents[1]);
    try std.testing.expectEqual(@as(u32, 2), tip_fc.parents[2]);
    try std.testing.expectEqual(@as(u32, count), tip_fc.generation);

    var cur: u32 = tip_fc.parents[0];
    var steps: usize = 1;
    while (steps < count) {
        const fc = (try chain.loadFast(io, cur)) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(cur + 1, fc.generation);
        try std.testing.expectEqual(@as(i64, 1700000000) + @as(i64, cur) * 10, fc.committer_time);
        if (cur == 0) {
            try std.testing.expectEqual(@as(usize, 0), fc.parent_count);
            break;
        }
        try std.testing.expectEqual(@as(usize, 1), fc.parent_count);
        try std.testing.expectEqual(cur - 1, fc.parents[0]);
        cur = fc.parents[0];
        steps += 1;
    }
    try std.testing.expectEqual(@as(u32, 0), cur);

    // Verify oidAt matches across all indices and returns null out of bounds.
    try std.testing.expectEqual(@as(?objects.Oid, oids[0]), try chain.oidAt(io, 0));
    try std.testing.expectEqual(@as(?objects.Oid, oids[123]), try chain.oidAt(io, 123));
    try std.testing.expectEqual(@as(?objects.Oid, oids[count - 1]), try chain.oidAt(io, count - 1));
    try std.testing.expectEqual(@as(?objects.Oid, null), try chain.oidAt(io, count));
    try std.testing.expectEqual(@as(?FastCommit, null), try chain.loadFast(io, count));
}
