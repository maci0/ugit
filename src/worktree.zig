// SPDX-License-Identifier: GPL-3.0-only
//! Index/tree decoding and checked worktree access.
const std = @import("std");
const Repo = @import("Repo.zig");
const diff = @import("diff.zig");
const graph = @import("graph.zig");
const objects = @import("objects.zig");
const pack = @import("pack.zig");
const sparse = @import("sparse.zig");

pub const max_entries: usize = 2_000_000;
pub const max_index_bytes: usize = 256 * 1024 * 1024;

inline fn readIntFast(comptime T: type, bytes: *const [@sizeOf(T)]u8, comptime endian: std.builtin.Endian) T {
    const vec: @Vector(@sizeOf(T), u8) = bytes.*;
    const v: T = @bitCast(vec);
    return if (@import("builtin").cpu.arch.endian() == endian) v else @byteSwap(v);
}

const assume_valid_flag: u16 = 0x8000;
const extended_flag: u16 = 0x4000;
const skip_worktree_flag: u16 = 0x4000;
const known_extended_flags: u16 = 0x6000;

pub const Entry = struct {
    path: []const u8,
    oid: objects.Oid,
    mode: u32,
    ctime_sec: u32 = 0,
    ctime_nsec: u32 = 0,
    mtime_sec: u32 = 0,
    mtime_nsec: u32 = 0,
    dev: u32 = 0,
    ino: u32 = 0,
    uid: u32 = 0,
    gid: u32 = 0,
    file_size: u32 = 0,
    has_stat: bool = false,
    stage: u2 = 0,
    /// Skip-worktree and intent-to-add bits of an index v3 entry.
    extended_flags: u16 = 0,
    assume_valid: bool = false,

    pub fn skipWorktree(self: Entry) bool {
        return (self.extended_flags & skip_worktree_flag) != 0;
    }

    pub fn setSkipWorktree(self: *Entry, skip: bool) void {
        if (skip) self.extended_flags |= skip_worktree_flag else self.extended_flags &= ~skip_worktree_flag;
    }

    pub fn sameContent(self: Entry, other: Entry) bool {
        return self.mode == other.mode and std.mem.eql(u8, &self.oid, &other.oid);
    }

    /// Takes over the stat data of `src`, which must have the same content.
    pub fn copyStat(self: *Entry, src: Entry) void {
        self.ctime_sec = src.ctime_sec;
        self.ctime_nsec = src.ctime_nsec;
        self.mtime_sec = src.mtime_sec;
        self.mtime_nsec = src.mtime_nsec;
        self.dev = src.dev;
        self.ino = src.ino;
        self.uid = src.uid;
        self.gid = src.gid;
        self.file_size = src.file_size;
        self.has_stat = src.has_stat;
    }

    /// True when Git takes the file as unchanged without looking at it.
    pub fn ignoresWorktree(self: Entry) bool {
        return self.assume_valid or self.skipWorktree();
    }
};

pub const IndexData = struct {
    entries: []Entry,
    mtime_ns: i96,
};

pub const BorrowedIndex = struct {
    entries: []Entry,
    backing: []u8,
    mmap: ?std.Io.File.MemoryMap = null,
    io: ?std.Io = null,
    mtime_ns: i96,
    root_tree_oid: ?objects.Oid = null,

    pub fn deinit(self: BorrowedIndex, allocator: std.mem.Allocator) void {
        if (self.entries.len > 0) allocator.free(self.entries);
        if (self.mmap) |mm_val| {
            var mm = mm_val;
            if (self.io) |io| mm.destroy(io);
        }
        if (self.backing.len > 0) allocator.free(self.backing);
    }
};

pub const TreeEntry = struct {
    path: []const u8,
    oid: objects.Oid,
    mode: u32,
};

pub const EntryInspection = struct {
    mode: ?u32,
    oid: ?objects.Oid,
};

pub fn free(repo: Repo, entries: []Entry) void {
    for (entries) |entry| repo.allocator.free(entry.path);
    repo.allocator.free(entries);
}

fn validDotSegment(seg: []const u8) bool {
    if (seg.len == 1) return false;
    if (seg.len == 2 and seg[1] == '.') return false;
    if (seg.len == 4 and
        (seg[1] | 0x20) == 'g' and
        (seg[2] | 0x20) == 'i' and
        (seg[3] | 0x20) == 't')
    {
        return false;
    }
    return true;
}

inline fn validSegment(seg: []const u8) bool {
    if (seg.len == 0) return false;
    if (seg[0] == '.') return validDotSegment(seg);
    return true;
}

fn validPathSlow(path: []const u8) bool {
    if (path.len == 0 or path.len > 4096 or path[0] == '/') return false;
    var seg_start: usize = 0;
    for (path, 0..) |b, i| {
        if (b == 0 or b == '\\') return false;
        if (b == '/') {
            if (!validSegment(path[seg_start..i])) return false;
            seg_start = i + 1;
        }
    }
    return validSegment(path[seg_start..]);
}

pub fn validPath(path: []const u8) bool {
    if (path.len == 0 or path.len > 4096 or path[0] == '/' or path[path.len - 1] == '/') return false;
    const v_zero: @Vector(16, u8) = @splat(0);
    const v_bslash: @Vector(16, u8) = @splat('\\');
    const v_slash: @Vector(16, u8) = @splat('/');
    const v_dot: @Vector(16, u8) = @splat('.');
    var prev_slash: u16 = 1;
    var bad_vec: @Vector(16, bool) = @splat(false);
    var susp_acc: u16 = 0;
    var i: usize = 0;
    while (i + 16 <= path.len) : (i += 16) {
        const chunk: @Vector(16, u8) = path[i..][0..16].*;
        bad_vec = bad_vec | (chunk == v_zero) | (chunk == v_bslash);
        const slashes: u16 = @bitCast(chunk == v_slash);
        const dots: u16 = @bitCast(chunk == v_dot);
        susp_acc |= ((slashes << 1) | prev_slash) & (slashes | dots);
        prev_slash = slashes >> 15;
    }
    if (i < path.len and path.len >= 16) {
        const tail_start = path.len - 16;
        const tail_prev: u16 = @intFromBool(path[tail_start - 1] == '/');
        const chunk: @Vector(16, u8) = path[tail_start..][0..16].*;
        bad_vec = bad_vec | (chunk == v_zero) | (chunk == v_bslash);
        const slashes: u16 = @bitCast(chunk == v_slash);
        const dots: u16 = @bitCast(chunk == v_dot);
        susp_acc |= ((slashes << 1) | tail_prev) & (slashes | dots);
        i = path.len;
    }
    if (@reduce(.Or, bad_vec)) return false;
    var prev_is_slash = prev_slash != 0;
    while (i < path.len) : (i += 1) {
        const b = path[i];
        if (b == 0 or b == '\\') return false;
        if (prev_is_slash and (b == '/' or b == '.')) {
            susp_acc = 1;
        }
        prev_is_slash = (b == '/');
    }
    if (susp_acc != 0) return validPathSlow(path);
    return true;
}

/// Caller releases the returned entries with free.
pub fn tree(repo: Repo, commit_or_tree_oid: objects.Oid) ![]Entry {
    if (std.mem.eql(u8, &commit_or_tree_oid, &Repo.empty_tree_oid)) {
        return repo.allocator.alloc(Entry, 0);
    }
    const root_tree_oid: objects.Oid = blk: {
        var cur_oid = commit_or_tree_oid;
        var depth: usize = 0;
        while (depth < 8) : (depth += 1) {
            const obj = try repo.object(cur_oid);
            defer repo.allocator.free(obj.data);
            switch (obj.kind) {
                .tree => break :blk cur_oid,
                .commit => {
                    var header: graph.CommitHeader = undefined;
                    try graph.parseCommitHeader(obj.data, &header);
                    break :blk header.tree;
                },
                .tag => {
                    if (!std.mem.startsWith(u8, obj.data, "object ") or obj.data.len < 47) return error.InvalidObject;
                    cur_oid = try objects.parseOid(obj.data[7..47]);
                },
                .blob => return error.NotCommit,
            }
        }
        return error.NotCommit;
    };

    const Pending = struct { oid: objects.Oid, path: []const u8 };
    var pending: std.ArrayList(Pending) = .empty;
    defer {
        for (pending.items) |item| repo.allocator.free(item.path);
        pending.deinit(repo.allocator);
    }
    try pending.ensureUnusedCapacity(repo.allocator, 1);
    // misra-lint: allow try_before_release Ownership moves into pending without a fallible step; pending's defer frees every path.
    const root_path = try repo.allocator.dupe(u8, "");
    pending.appendAssumeCapacity(.{ .oid = root_tree_oid, .path = root_path });

    var result: std.ArrayList(Entry) = .empty;
    errdefer {
        for (result.items) |item| repo.allocator.free(item.path);
        result.deinit(repo.allocator);
    }

    var path_buf: [4096]u8 = undefined;
    var next: usize = 0;
    while (next < pending.items.len) : (next += 1) {
        const item = pending.items[next];
        const object = try repo.object(item.oid);
        defer repo.allocator.free(object.data);
        if (object.kind != .tree) return error.InvalidTree;
        var position: usize = 0;
        while (position < object.data.len) {
            const rest = object.data[position..];
            const space = std.mem.findScalar(u8, rest, ' ') orelse return error.InvalidTree;
            const zero = std.mem.findScalar(u8, rest, 0) orelse return error.InvalidTree;
            if (zero <= space or rest.len - zero - 1 < 20) return error.InvalidTree;
            const mode = try std.fmt.parseInt(u32, rest[0..space], 8);
            const name = rest[space + 1 .. zero];
            if (std.mem.findScalar(u8, name, '/') != null or !validPath(name)) return error.UnsafeTreePath;
            const path = std.mem.print(&path_buf, "{s}{s}{s}", .{
                item.path,
                if (item.path.len == 0) "" else "/",
                name,
            }) catch return error.UnsafeTreePath;
            const oid: objects.Oid = rest[zero + 1 ..][0..20].*;
            if (mode == 0o40000) {
                if (pending.items.len >= max_entries) return error.TooManyFiles;
                const path_copy = try repo.allocator.dupe(u8, path);
                errdefer repo.allocator.free(path_copy);
                try pending.append(repo.allocator, .{ .oid = oid, .path = path_copy });
            } else if (mode == 0o100644 or mode == 0o100755 or mode == 0o120000) {
                if (result.items.len >= max_entries) return error.TooManyFiles;
                const path_copy = try repo.allocator.dupe(u8, path);
                errdefer repo.allocator.free(path_copy);
                try result.append(repo.allocator, .{ .path = path_copy, .oid = oid, .mode = mode });
            } else return error.UnsupportedTreeMode;
            position += zero + 21;
        }
    }
    std.mem.sort(Entry, result.items, {}, less);
    if (hasPathCollision(result.items)) return error.InvalidTree;
    return result.toOwnedSlice(repo.allocator);
}

fn compareDirPrefixToEntry(prefix: []const u8, entry: Entry) std.math.Order {
    const min_len = @min(prefix.len, entry.path.len);
    const ord = std.mem.order(u8, prefix[0..min_len], entry.path[0..min_len]);
    if (ord != .eq) return ord;
    if (entry.path.len == prefix.len) return .gt;
    if (entry.path.len < prefix.len) return .gt;
    return std.math.order('/', entry.path[prefix.len]);
}

/// Returns true if sorted `entries` contain duplicate paths or a file/directory prefix collision
/// (such as `"foo"` alongside `"foo/baz"`, even when `"foo-bar"` sorts between them).
pub fn hasPathCollision(entries: []const Entry) bool {
    for (entries, 0..) |entry, i| {
        if (i > 0 and std.mem.eql(u8, entries[i - 1].path, entry.path)) return true;
        const next_idx = std.sort.lowerBound(Entry, entries[i + 1 ..], entry.path, compareDirPrefixToEntry);
        if (next_idx < entries.len - (i + 1)) {
            const cand = entries[i + 1 + next_idx].path;
            if (cand.len > entry.path.len and std.mem.startsWith(u8, cand, entry.path) and cand[entry.path.len] == '/') {
                return true;
            }
        }
    }
    return false;
}

fn less(_: void, a: Entry, b: Entry) bool {
    const ord = std.mem.order(u8, a.path, b.path);
    if (ord != .eq) return ord == .lt;
    return a.stage < b.stage;
}

/// Caller releases `result.entries` with `free`. Accepts Git index versions 2/3.
/// Also returns the index file's modification time in nanoseconds for racy-git checks.
pub fn indexWithMeta(repo: Repo) !IndexData {
    const file = repo.openIndex() catch |err| switch (err) {
        error.FileNotFound => return .{ .entries = try repo.allocator.alloc(Entry, 0), .mtime_ns = 0 },
        else => return err,
    };
    defer file.close(repo.io);
    const stat = try file.stat(repo.io);
    var read_buf: [16384]u8 = undefined;
    var file_reader = file.reader(repo.io, &read_buf);
    const bytes = try file_reader.interface.allocRemaining(repo.allocator, .limited(max_index_bytes));
    defer repo.allocator.free(bytes);

    if (bytes.len < 32 or !std.mem.eql(u8, bytes[0..4], "DIRC")) return error.InvalidIndex;
    const version = std.mem.readInt(u32, bytes[4..8], .big);
    if (version != 2 and version != 3) return error.UnsupportedIndexVersion;
    var digest: objects.Oid = undefined;
    std.crypto.hash.Sha1.hash(bytes[0 .. bytes.len - 20], &digest, .{});
    if (!std.mem.eql(u8, &digest, bytes[bytes.len - 20 ..])) return error.InvalidIndex;
    const count = std.mem.readInt(u32, bytes[8..12], .big);
    if (count > max_entries) return error.TooManyFiles;

    var entries = try std.ArrayList(Entry).initCapacity(repo.allocator, count);
    errdefer {
        for (entries.items) |entry| repo.allocator.free(entry.path);
        entries.deinit(repo.allocator);
    }

    const body_end = bytes.len - 20;
    var offset: usize = 12;
    for (0..count) |_| {
        if (offset > body_end or body_end - offset < 63) return error.InvalidIndex;
        const header = bytes[offset..][0..62];
        const flags = std.mem.readInt(u16, header[60..62], .big);
        const stage: u2 = @truncate((flags >> 12) & 3);
        const extra: usize = if ((flags & 0x4000) != 0) 2 else 0;
        const name_start = offset + 62 + extra;
        if (name_start >= body_end) return error.InvalidIndex;

        const flag_len: usize = flags & 0x0fff;
        const remaining = body_end - name_start;
        const extended_flags: u16 = if (extra == 0) 0 else std.mem.readInt(u16, bytes[offset + 62 ..][0..2], .big);
        if ((extended_flags & ~known_extended_flags) != 0) return error.InvalidIndex;
        const length = if (flag_len < 0x0fff) blk: {
            if (flag_len >= remaining or bytes[name_start + flag_len] != 0) return error.InvalidIndex;
            break :blk flag_len;
        } else std.mem.findScalar(u8, bytes[name_start..body_end], 0) orelse return error.InvalidIndex;

        if (length > 4096) return error.UnsafeTreePath;
        const name = bytes[name_start..][0..length];
        if (!validPath(name)) return error.UnsafeTreePath;

        const ctime_sec = std.mem.readInt(u32, header[0..4], .big);
        const ctime_nsec = std.mem.readInt(u32, header[4..8], .big);
        const mtime_sec = std.mem.readInt(u32, header[8..12], .big);
        const mtime_nsec = std.mem.readInt(u32, header[12..16], .big);
        const dev = std.mem.readInt(u32, header[16..20], .big);
        const ino = std.mem.readInt(u32, header[20..24], .big);
        const mode = std.mem.readInt(u32, header[24..28], .big);
        const uid = std.mem.readInt(u32, header[28..32], .big);
        const gid = std.mem.readInt(u32, header[32..36], .big);
        const file_size = std.mem.readInt(u32, header[36..40], .big);
        const has_stat = (mtime_sec != 0 or file_size != 0 or ino != 0);

        const copy = try repo.allocator.dupe(u8, name);
        entries.appendAssumeCapacity(.{
            .path = copy,
            .oid = header[40..60].*,
            .mode = mode,
            .ctime_sec = ctime_sec,
            .ctime_nsec = ctime_nsec,
            .mtime_sec = mtime_sec,
            .mtime_nsec = mtime_nsec,
            .dev = dev,
            .ino = ino,
            .uid = uid,
            .gid = gid,
            .file_size = file_size,
            .has_stat = has_stat,
            .stage = stage,
            .extended_flags = extended_flags,
            .assume_valid = (flags & assume_valid_flag) != 0,
        });
        const entry_size = 62 + extra + length + 1;
        offset += (entry_size + 7) & ~@as(usize, 7);
    }
    if (offset > body_end) return error.InvalidIndex;
    try sparse.clearPresent(repo, entries.items);
    return .{
        .entries = try entries.toOwnedSlice(repo.allocator),
        .mtime_ns = stat.mtime.nanoseconds,
    };
}

/// Caller releases the returned entries with free. Accepts Git index versions 2/3.
pub fn index(repo: Repo) ![]Entry {
    const data = try indexWithMeta(repo);
    return data.entries;
}

/// Verifies the trailing 20-byte SHA-1 checksum of `.git/index`.
/// Returns cleanly when `.git/index` does not exist.
pub fn verifyIndexChecksum(repo: Repo) !void {
    const file = repo.openIndex() catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer file.close(repo.io);
    var read_buf: [16384]u8 = undefined;
    var file_reader = file.reader(repo.io, &read_buf);
    const bytes = try file_reader.interface.allocRemaining(repo.allocator, .limited(max_index_bytes));
    defer repo.allocator.free(bytes);

    if (bytes.len < 32 or !std.mem.eql(u8, bytes[0..4], "DIRC")) return error.InvalidIndex;
    const version = std.mem.readInt(u32, bytes[4..8], .big);
    if (version != 2 and version != 3) return error.UnsupportedIndexVersion;
    var digest: objects.Oid = undefined;
    std.crypto.hash.Sha1.hash(bytes[0 .. bytes.len - 20], &digest, .{});
    if (!std.mem.eql(u8, &digest, bytes[bytes.len - 20 ..])) return error.InvalidIndex;
}

/// Reads `.git/index` once and borrows every entry path directly from `backing`.
/// Skips full-file SHA-1 verification for read-only callers (matching Git's read_index).
/// Caller releases with `BorrowedIndex.deinit(repo.allocator)`.
pub fn indexBorrowed(repo: Repo) !BorrowedIndex {
    const file = repo.openIndex() catch |err| switch (err) {
        error.FileNotFound => {
            const empty_entries = try repo.allocator.alloc(Entry, 0);
            errdefer repo.allocator.free(empty_entries);
            const empty_backing = try repo.allocator.alloc(u8, 0);
            return .{ .entries = empty_entries, .backing = empty_backing, .mtime_ns = 0 };
        },
        else => return err,
    };
    defer file.close(repo.io);
    const stat = try file.stat(repo.io);
    if (stat.size > max_index_bytes) return error.InvalidIndex;
    const file_len = std.math.cast(usize, stat.size) orelse return error.InvalidIndex;

    var mm_opt: ?std.Io.File.MemoryMap = null;
    if (@sizeOf(usize) >= 8 and file_len >= 65536) {
        if (file.createMemoryMap(repo.io, .{
            .len = file_len,
            .protection = .{ .read = true, .write = false },
            .populate = false,
        })) |mm| {
            if (@import("builtin").os.tag == .linux) {
                _ = std.os.linux.madvise(mm.memory.ptr, mm.memory.len, std.os.linux.MADV.SEQUENTIAL);
            }
            mm_opt = mm;
        } else |_| {}
    }
    errdefer if (mm_opt) |*mm| mm.destroy(repo.io);

    const alloc_backing: []u8 = if (mm_opt == null) blk: {
        const buf = try repo.allocator.alloc(u8, file_len);
        errdefer repo.allocator.free(buf);
        if (file_len > 0) {
            const got = try file.readPositionalAll(repo.io, buf, 0);
            if (got != file_len) return error.InvalidIndex;
        }
        break :blk buf;
    } else &.{};
    errdefer if (alloc_backing.len > 0) repo.allocator.free(alloc_backing);

    const backing: []const u8 = if (mm_opt) |mm| mm.memory else alloc_backing;

    if (backing.len < 32 or !std.mem.eql(u8, backing[0..4], "DIRC")) return error.InvalidIndex;
    const version = readIntFast(u32, backing[4..8], .big);
    if (version != 2 and version != 3) return error.UnsupportedIndexVersion;
    const count = readIntFast(u32, backing[8..12], .big);
    if (count > max_entries) return error.TooManyFiles;

    var entries = try std.ArrayList(Entry).initCapacity(repo.allocator, count);
    errdefer entries.deinit(repo.allocator);

    const body_end = backing.len - 20;
    var offset: usize = 12;
    var has_conflict_stage = false;
    for (0..count) |_| {
        if (offset > body_end or body_end - offset < 63) return error.InvalidIndex;
        const header = backing[offset..][0..62];
        const flags = readIntFast(u16, header[60..62], .big);
        const stage: u2 = @truncate((flags >> 12) & 3);
        if (stage != 0) has_conflict_stage = true;
        const extra: usize = if ((flags & 0x4000) != 0) 2 else 0;
        const name_start = offset + 62 + extra;
        if (name_start >= body_end) return error.InvalidIndex;

        const flag_len: usize = flags & 0x0fff;
        const remaining = body_end - name_start;
        const extended_flags: u16 = if (extra == 0) 0 else readIntFast(u16, backing[offset + 62 ..][0..2], .big);
        if ((extended_flags & ~known_extended_flags) != 0) return error.InvalidIndex;
        const length = if (flag_len < 0x0fff) blk: {
            if (flag_len >= remaining or backing[name_start + flag_len] != 0) return error.InvalidIndex;
            break :blk flag_len;
        } else std.mem.findScalar(u8, backing[name_start..body_end], 0) orelse return error.InvalidIndex;

        if (length > 4096) return error.UnsafeTreePath;
        const name = backing[name_start..][0..length];
        if (!validPath(name)) return error.UnsafeTreePath;

        const ctime_sec = readIntFast(u32, header[0..4], .big);
        const ctime_nsec = readIntFast(u32, header[4..8], .big);
        const mtime_sec = readIntFast(u32, header[8..12], .big);
        const mtime_nsec = readIntFast(u32, header[12..16], .big);
        const dev = readIntFast(u32, header[16..20], .big);
        const ino = readIntFast(u32, header[20..24], .big);
        const mode = readIntFast(u32, header[24..28], .big);
        const uid = readIntFast(u32, header[28..32], .big);
        const gid = readIntFast(u32, header[32..36], .big);
        const file_size = readIntFast(u32, header[36..40], .big);
        const has_stat = (mtime_sec != 0 or file_size != 0 or ino != 0);

        entries.appendAssumeCapacity(.{
            .path = name,
            .oid = header[40..60].*,
            .mode = mode,
            .ctime_sec = ctime_sec,
            .ctime_nsec = ctime_nsec,
            .mtime_sec = mtime_sec,
            .mtime_nsec = mtime_nsec,
            .dev = dev,
            .ino = ino,
            .uid = uid,
            .gid = gid,
            .file_size = file_size,
            .has_stat = has_stat,
            .stage = stage,
            .extended_flags = extended_flags,
            .assume_valid = (flags & assume_valid_flag) != 0,
        });
        const entry_size = 62 + extra + length + 1;
        offset += (entry_size + 7) & ~@as(usize, 7);
    }
    if (offset > body_end) return error.InvalidIndex;
    try sparse.clearPresent(repo, entries.items);
    var root_tree_oid: ?objects.Oid = null;
    if (!has_conflict_stage) {
        const max_index_extensions: usize = 64;
        var ext_count: usize = 0;
        while (ext_count < max_index_extensions and body_end - offset >= 8) : (ext_count += 1) {
            const ext_sig = backing[offset..][0..4];
            const ext_len = std.math.cast(usize, readIntFast(u32, backing[offset + 4 ..][0..4], .big)) orelse break;
            const data_start = offset + 8;
            if (ext_len > body_end - data_start) break;
            if (std.mem.eql(u8, ext_sig, "TREE")) {
                root_tree_oid = parseRootCacheTree(backing[data_start..][0..ext_len], entries.items.len);
                break;
            }
            offset = data_start + ext_len;
        }
    }
    return .{
        .entries = try entries.toOwnedSlice(repo.allocator),
        .backing = alloc_backing,
        .mmap = mm_opt,
        .io = if (mm_opt != null) repo.io else null,
        .mtime_ns = stat.mtime.nanoseconds,
        .root_tree_oid = root_tree_oid,
    };
}

/// Reads only the root cache-tree OID from the index without allocating `Entry` structs.
/// Returns `null` if the index is missing, has conflict stages, or lacks a valid root `TREE` extension.
pub fn indexRootTreeOid(repo: Repo) !?objects.Oid {
    const file = repo.openIndex() catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer file.close(repo.io);
    const stat = try file.stat(repo.io);
    if (stat.size > max_index_bytes) return error.InvalidIndex;
    const file_len = std.math.cast(usize, stat.size) orelse return error.InvalidIndex;

    var mm_opt: ?std.Io.File.MemoryMap = null;
    if (@sizeOf(usize) >= 8 and file_len >= 65536) {
        if (file.createMemoryMap(repo.io, .{
            .len = file_len,
            .protection = .{ .read = true, .write = false },
            .populate = false,
        })) |mm| {
            if (@import("builtin").os.tag == .linux) {
                _ = std.os.linux.madvise(mm.memory.ptr, mm.memory.len, std.os.linux.MADV.SEQUENTIAL);
            }
            mm_opt = mm;
        } else |_| {}
    }
    defer if (mm_opt) |*mm| mm.destroy(repo.io);

    const alloc_backing: []u8 = if (mm_opt == null) blk: {
        const buf = try repo.allocator.alloc(u8, file_len);
        errdefer repo.allocator.free(buf);
        if (file_len > 0) {
            const got = try file.readPositionalAll(repo.io, buf, 0);
            if (got != file_len) return error.InvalidIndex;
        }
        break :blk buf;
    } else &.{};
    defer if (alloc_backing.len > 0) repo.allocator.free(alloc_backing);

    const backing: []const u8 = if (mm_opt) |mm| mm.memory else alloc_backing;
    if (backing.len < 32 or !std.mem.eql(u8, backing[0..4], "DIRC")) return error.InvalidIndex;
    const version = readIntFast(u32, backing[4..8], .big);
    if (version != 2 and version != 3) return error.UnsupportedIndexVersion;
    const count = readIntFast(u32, backing[8..12], .big);
    if (count > max_entries) return error.TooManyFiles;

    const body_end = backing.len - 20;
    var offset: usize = 12;
    for (0..count) |_| {
        if (offset > body_end or body_end - offset < 63) return error.InvalidIndex;
        const flags = readIntFast(u16, backing[offset + 60 ..][0..2], .big);
        if (((flags >> 12) & 3) != 0) return null;
        const extra: usize = if ((flags & 0x4000) != 0) 2 else 0;
        const name_start = offset + 62 + extra;
        if (name_start >= body_end) return error.InvalidIndex;
        const flag_len: usize = flags & 0x0fff;
        const remaining = body_end - name_start;
        const length = if (flag_len < 0x0fff) blk: {
            if (flag_len >= remaining or backing[name_start + flag_len] != 0) return error.InvalidIndex;
            break :blk flag_len;
        } else std.mem.findScalar(u8, backing[name_start..body_end], 0) orelse return error.InvalidIndex;
        const entry_size = 62 + extra + length + 1;
        offset += (entry_size + 7) & ~@as(usize, 7);
    }
    if (offset > body_end) return error.InvalidIndex;

    const max_index_extensions: usize = 64;
    var ext_count: usize = 0;
    while (ext_count < max_index_extensions and body_end - offset >= 8) : (ext_count += 1) {
        const ext_sig = backing[offset..][0..4];
        const ext_len = std.math.cast(usize, readIntFast(u32, backing[offset + 4 ..][0..4], .big)) orelse break;
        const data_start = offset + 8;
        if (ext_len > body_end - data_start) break;
        if (std.mem.eql(u8, ext_sig, "TREE")) {
            return parseRootCacheTree(backing[data_start..][0..ext_len], count);
        }
        offset = data_start + ext_len;
    }
    return null;
}

fn parseRootCacheTree(ext_data: []const u8, expected_entries: usize) ?objects.Oid {
    if (ext_data.len < 2 or ext_data[0] != 0) return null;
    const nl = std.mem.findScalarPos(u8, ext_data, 1, '\n') orelse return null;
    const header = ext_data[1..nl];
    const space = std.mem.findScalar(u8, header, ' ') orelse return null;
    const count = std.fmt.parseInt(i64, header[0..space], 10) catch return null;
    if (count < 0) return null;
    const count_usize = std.math.cast(usize, count) orelse return null;
    if (count_usize != expected_entries) return null;
    _ = std.fmt.parseInt(usize, header[space + 1 ..], 10) catch return null;
    if (ext_data.len - nl - 1 < 20) return null;
    return ext_data[nl + 1 ..][0..20].*;
}

fn validateAndCheckQuoteImpl(comptime quote_path: bool, path: []const u8) !bool {
    if (path.len == 0 or path.len > 4096 or path[0] == '/' or path[path.len - 1] == '/') return error.UnsafeTreePath;
    const v_bslash: @Vector(16, u8) = @splat('\\');
    const v_slash: @Vector(16, u8) = @splat('/');
    const v_dot: @Vector(16, u8) = @splat('.');
    const v_quote: @Vector(16, u8) = @splat('"');
    const v_bias: @Vector(16, u8) = @splat(96);
    const v_nonprint_i8: @Vector(16, i8) = @splat(-33);
    const v_32: @Vector(16, u8) = @splat(32);
    const v_127: @Vector(16, u8) = @splat(127);
    var prev_slash: u16 = 1;
    var special_vec: @Vector(16, bool) = @splat(false);
    var susp_acc: u16 = 0;
    var i: usize = 0;
    while (i + 16 <= path.len) : (i += 16) {
        const chunk: @Vector(16, u8) = path[i..][0..16].*;
        const slashes: u16 = @bitCast(chunk == v_slash);
        const dots: u16 = @bitCast(chunk == v_dot);
        susp_acc |= ((slashes << 1) | prev_slash) & (slashes | dots);
        prev_slash = slashes >> 15;
        const range_bad = if (quote_path)
            @as(@Vector(16, i8), @bitCast(chunk +% v_bias)) >= v_nonprint_i8
        else
            (chunk < v_32) | (chunk == v_127);
        special_vec = special_vec | range_bad | (chunk == v_quote) | (chunk == v_bslash);
    }
    if (i < path.len and path.len >= 16) {
        const tail_start = path.len - 16;
        const tail_prev: u16 = @intFromBool(path[tail_start - 1] == '/');
        const chunk: @Vector(16, u8) = path[tail_start..][0..16].*;
        const slashes: u16 = @bitCast(chunk == v_slash);
        const dots: u16 = @bitCast(chunk == v_dot);
        susp_acc |= ((slashes << 1) | tail_prev) & (slashes | dots);
        const range_bad = if (quote_path)
            @as(@Vector(16, i8), @bitCast(chunk +% v_bias)) >= v_nonprint_i8
        else
            (chunk < v_32) | (chunk == v_127);
        special_vec = special_vec | range_bad | (chunk == v_quote) | (chunk == v_bslash);
        i = path.len;
    }
    if (i < path.len) {
        const lut = if (quote_path) &quote_lut_ascii else &quote_lut_utf8;
        var qmask: u8 = 0;
        var prev_is_slash = prev_slash != 0;
        while (i < path.len) : (i += 1) {
            const b = path[i];
            if (b == 0 or b == '\\') return error.UnsafeTreePath;
            if (prev_is_slash and (b == '/' or b == '.')) {
                susp_acc = 1;
            }
            prev_is_slash = (b == '/');
            qmask |= lut[b];
        }
        if (susp_acc != 0 and !validPathSlow(path)) return error.UnsafeTreePath;
        return qmask != 0;
    }
    if (@reduce(.Or, special_vec)) {
        for (path) |b| {
            if (b == 0 or b == '\\') return error.UnsafeTreePath;
        }
        if (susp_acc != 0 and !validPathSlow(path)) return error.UnsafeTreePath;
        return true;
    }
    if (susp_acc != 0 and !validPathSlow(path)) return error.UnsafeTreePath;
    return false;
}

fn validateAndCheckQuote(path: []const u8, quote_path: bool) !bool {
    return if (quote_path)
        validateAndCheckQuoteImpl(true, path)
    else
        validateAndCheckQuoteImpl(false, path);
}

fn writeQuotedBody(out: *std.Io.Writer, path: []const u8, quote_path: bool) !void {
    try out.writeByte('"');
    for (path) |byte| switch (byte) {
        '\\' => try out.writeAll("\\\\"),
        '"' => try out.writeAll("\\\""),
        7 => try out.writeAll("\\a"),
        8 => try out.writeAll("\\b"),
        9 => try out.writeAll("\\t"),
        10 => try out.writeAll("\\n"),
        11 => try out.writeAll("\\v"),
        12 => try out.writeAll("\\f"),
        13 => try out.writeAll("\\r"),
        else => if (byte < 32 or byte == 127 or (quote_path and byte >= 128))
            try out.print("\\{o:0>3}", .{byte})
        else
            try out.writeByte(byte),
    };
    try out.writeByte('"');
}

const IndexStream = struct {
    file: std.Io.File,
    io: std.Io,
    buf: []u8,
    start: usize,
    end: usize,
    file_pos: usize,
    body_end: usize,

    inline fn ensure(self: *IndexStream, min_bytes: usize) !usize {
        const avail = self.end - self.start;
        if (avail >= min_bytes) return avail;
        return self.refill(min_bytes);
    }

    fn refill(self: *IndexStream, min_bytes: usize) !usize {
        const rem = self.end - self.start;
        if (rem > 0 and self.start > 0) {
            @memmove(self.buf[0..rem], self.buf[self.start..self.end]);
        }
        self.start = 0;
        self.end = rem;
        var zero_reads: usize = 0;
        while (self.end < min_bytes and self.file_pos < self.body_end) {
            const max_read = @min(self.buf.len - self.end, self.body_end - self.file_pos);
            if (max_read == 0) break;
            const n = self.file.readStreaming(self.io, &.{self.buf[self.end .. self.end + max_read]}) catch |err| switch (err) {
                error.EndOfStream => break,
                else => return err,
            };
            if (n == 0) {
                zero_reads += 1;
                if (zero_reads >= 16) return error.InvalidIndex;
                continue;
            }
            zero_reads = 0;
            self.end += n;
            self.file_pos += n;
        }
        return self.end - self.start;
    }
};

pub const FastOut = struct {
    writer: *std.Io.Writer,
    buf: [65536]u8 = undefined,
    len: usize = 0,

    pub inline fn ensureSpace(self: *FastOut, needed: usize) !bool {
        if (needed <= self.buf.len - self.len) return true;
        return self.ensureSpaceSlow(needed);
    }

    fn ensureSpaceSlow(self: *FastOut, needed: usize) !bool {
        try self.flush();
        return needed <= self.buf.len;
    }

    pub inline fn writeAll(self: *FastOut, data: []const u8) !void {
        if (data.len <= self.buf.len - self.len) {
            objects.copyBytes(self.buf[self.len..][0..data.len], data);
            self.len += data.len;
            return;
        }
        return self.writeAllSlow(data);
    }

    fn writeAllSlow(self: *FastOut, data: []const u8) !void {
        try self.flush();
        if (data.len <= self.buf.len) {
            objects.copyBytes(self.buf[0..data.len], data);
            self.len = data.len;
            return;
        }
        try self.writer.writeAll(data);
    }

    pub fn writeByte(self: *FastOut, byte: u8) !void {
        if (self.len == self.buf.len) try self.flush();
        self.buf[self.len] = byte;
        self.len += 1;
    }

    pub fn flush(self: *FastOut) !void {
        if (self.len > 0) {
            try self.writer.writeAll(self.buf[0..self.len]);
            self.len = 0;
        }
    }
};

/// Streams tracked paths directly from `.git/index` through a bounded 128 KiB buffer
/// without allocating an `[]Entry` slice or loading the full index into memory.
pub fn streamLsFiles(
    repo: Repo,
    pathspecs: *const diff.Pathspecs,
    nul_terminated: bool,
    quote_path: bool,
    writer: *std.Io.Writer,
) !void {
    const file = repo.openIndex() catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer file.close(repo.io);
    const stat = try file.stat(repo.io);
    if (stat.size > max_index_bytes) return error.InvalidIndex;
    const file_len = std.math.cast(usize, stat.size) orelse return error.InvalidIndex;
    if (file_len < 32) return error.InvalidIndex;
    const body_end = file_len - 20;

    const stream_buf_cap: usize = @min(body_end, 128 * 1024);
    const buf = try repo.allocator.alloc(u8, stream_buf_cap);
    defer repo.allocator.free(buf);

    var stream: IndexStream = .{
        .file = file,
        .io = repo.io,
        .buf = buf,
        .start = 0,
        .end = 0,
        .file_pos = 0,
        .body_end = body_end,
    };

    if (try stream.ensure(12) < 12) return error.InvalidIndex;
    if (!std.mem.eql(u8, stream.buf[stream.start..][0..4], "DIRC")) return error.InvalidIndex;
    const version = readIntFast(u32, stream.buf[stream.start + 4 ..][0..4], .big);
    if (version != 2 and version != 3) return error.UnsupportedIndexVersion;
    const count = readIntFast(u32, stream.buf[stream.start + 8 ..][0..4], .big);
    if (count > max_entries) return error.TooManyFiles;
    stream.start += 12;

    var out: FastOut = .{ .writer = writer };
    if (!nul_terminated and pathspecs.len == 0 and quote_path) {
        for (0..count) |_| {
            if (stream.end - stream.start < 63) {
                if (try stream.ensure(63) < 63) return error.InvalidIndex;
            }
            const flags = readIntFast(u16, stream.buf[stream.start + 60 ..][0..2], .big);
            const extra: usize = if ((flags & 0x4000) != 0) 2 else 0;
            const flag_len: usize = flags & 0x0fff;

            var name_start: usize = 0;
            var length: usize = 0;
            if (flag_len < 0x0fff) {
                const entry_size = 62 + extra + flag_len + 1;
                const padded_size = (entry_size + 7) & ~@as(usize, 7);
                if (stream.end - stream.start < padded_size) {
                    if (try stream.ensure(padded_size) < padded_size) return error.InvalidIndex;
                }
                name_start = stream.start + 62 + extra;
                if (stream.buf[name_start + flag_len] != 0) return error.InvalidIndex;
                length = flag_len;
                stream.start += padded_size;
            } else {
                const max_needed = 62 + extra + 4097 + 8;
                const avail = try stream.ensure(max_needed);
                if (avail < 62 + extra + 1) return error.InvalidIndex;
                name_start = stream.start + 62 + extra;
                const search_end = stream.start + avail;
                const nul_rel = std.mem.findScalar(u8, stream.buf[name_start..search_end], 0) orelse return error.InvalidIndex;
                if (nul_rel > 4096) return error.UnsafeTreePath;
                const entry_size = 62 + extra + nul_rel + 1;
                const padded_size = (entry_size + 7) & ~@as(usize, 7);
                if (avail < padded_size) return error.InvalidIndex;
                length = nul_rel;
                stream.start += padded_size;
            }

            const name = stream.buf[name_start..][0..length];
            const needs_quote = try validateAndCheckQuoteImpl(true, name);
            if (!needs_quote) {
                stream.buf[name_start + length] = '\n';
                try out.writeAll(stream.buf[name_start .. name_start + length + 1]);
            } else {
                try out.flush();
                try writeQuotedBody(writer, name, true);
                try writer.writeByte('\n');
            }
        }
        try out.flush();
        return;
    }
    for (0..count) |_| {
        if (try stream.ensure(63) < 63) return error.InvalidIndex;
        const flags = readIntFast(u16, stream.buf[stream.start + 60 ..][0..2], .big);
        const extra: usize = if ((flags & 0x4000) != 0) 2 else 0;
        const flag_len: usize = flags & 0x0fff;

        var name_start: usize = 0;
        var length: usize = 0;
        if (flag_len < 0x0fff) {
            const entry_size = 62 + extra + flag_len + 1;
            const padded_size = (entry_size + 7) & ~@as(usize, 7);
            if (try stream.ensure(padded_size) < padded_size) return error.InvalidIndex;
            name_start = stream.start + 62 + extra;
            if (stream.buf[name_start + flag_len] != 0) return error.InvalidIndex;
            length = flag_len;
            stream.start += padded_size;
        } else {
            const max_needed = 62 + extra + 4097 + 8;
            const avail = try stream.ensure(max_needed);
            if (avail < 62 + extra + 1) return error.InvalidIndex;
            name_start = stream.start + 62 + extra;
            const search_end = stream.start + avail;
            const nul_rel = std.mem.findScalar(u8, stream.buf[name_start..search_end], 0) orelse return error.InvalidIndex;
            if (nul_rel > 4096) return error.UnsafeTreePath;
            const entry_size = 62 + extra + nul_rel + 1;
            const padded_size = (entry_size + 7) & ~@as(usize, 7);
            if (avail < padded_size) return error.InvalidIndex;
            length = nul_rel;
            stream.start += padded_size;
        }

        const name = stream.buf[name_start..][0..length];
        if (nul_terminated) {
            if (!validPath(name)) return error.UnsafeTreePath;
            if (pathspecs.len > 0 and !try pathspecs.matches(name)) continue;
            // Trailing byte in stream.buf is already verified to be 0.
            try out.writeAll(stream.buf[name_start .. name_start + length + 1]);
        } else {
            const needs_quote = try validateAndCheckQuote(name, quote_path);
            if (pathspecs.len > 0 and !try pathspecs.matches(name)) continue;
            if (!needs_quote) {
                stream.buf[name_start + length] = '\n';
                try out.writeAll(stream.buf[name_start .. name_start + length + 1]);
            } else {
                try out.flush();
                try writeQuotedBody(writer, name, quote_path);
                try writer.writeByte('\n');
            }
        }
    }
    try out.flush();
}

/// Bounded-stack streaming tree iterator yielding leaf entries in canonical Git tree order
/// without per-entry heap allocations.
pub const TreeIter = struct {
    const Frame = struct {
        data: []u8,
        offset: usize,
        prefix_len: usize,
    };

    repo: Repo,
    frames: [DirCache.max_depth]Frame = undefined,
    depth: usize = 0,
    path_buf: [4096]u8 = undefined,
    visited: usize = 0,

    pub fn init(repo: Repo, commit_oid: objects.Oid) !TreeIter {
        const peeled = try graph.peelObject(repo, commit_oid);
        defer repo.allocator.free(peeled.object.data);
        var header: graph.CommitHeader = undefined;
        try graph.parseCommitHeader(peeled.object.data, &header);
        return initTree(repo, header.tree);
    }

    pub fn initTree(repo: Repo, tree_oid: objects.Oid) !TreeIter {
        const root_obj = try repo.object(tree_oid);
        if (root_obj.kind != .tree) {
            repo.allocator.free(root_obj.data);
            return error.InvalidTree;
        }
        var self: TreeIter = .{ .repo = repo };
        self.frames[0] = .{ .data = root_obj.data, .offset = 0, .prefix_len = 0 };
        self.depth = 1;
        return self;
    }

    pub fn deinit(self: *TreeIter) void {
        while (self.depth > 0) {
            self.depth -= 1;
            self.repo.allocator.free(self.frames[self.depth].data);
        }
    }

    /// Returns the next leaf entry. `entry.path` is borrowed until the next `next` or `deinit` call.
    pub fn next(self: *TreeIter) !?TreeEntry {
        while (self.depth > 0) {
            const top = &self.frames[self.depth - 1];
            if (top.offset >= top.data.len) {
                self.repo.allocator.free(top.data);
                self.depth -= 1;
                continue;
            }
            self.visited += 1;
            if (self.visited > max_entries) return error.TooManyFiles;

            const rest = top.data[top.offset..];
            const space = findTreeSpace(rest) orelse return error.InvalidTree;
            const zero = std.mem.findScalarPos(u8, rest, space + 1, 0) orelse return error.InvalidTree;
            if (rest.len - zero - 1 < 20) return error.InvalidTree;
            const mode = try parseOctalMode(rest[0..space]);
            const name = rest[space + 1 .. zero];
            if (std.mem.findScalar(u8, name, '/') != null or !validPath(name)) return error.UnsafeTreePath;
            const oid: objects.Oid = rest[zero + 1 ..][0..20].*;
            top.offset += zero + 21;

            const extra_slash: usize = if (top.prefix_len > 0) 1 else 0;
            const name_part = try std.math.add(usize, extra_slash, name.len);
            const full_len = try std.math.add(usize, top.prefix_len, name_part);
            if (full_len > self.path_buf.len) return error.UnsafeTreePath;
            if (extra_slash == 1) self.path_buf[top.prefix_len] = '/';
            @memcpy(self.path_buf[top.prefix_len + extra_slash ..][0..name.len], name);

            if (mode == 0o40000) {
                if (self.depth >= DirCache.max_depth) return error.PathTooDeep;
                const child_obj = try self.repo.object(oid);
                if (child_obj.kind != .tree) {
                    self.repo.allocator.free(child_obj.data);
                    return error.InvalidTree;
                }
                self.frames[self.depth] = .{ .data = child_obj.data, .offset = 0, .prefix_len = full_len };
                self.depth += 1;
                continue;
            }
            if (mode != 0o100644 and mode != 0o100755 and mode != 0o120000 and mode != 0o160000) return error.UnsupportedTreeMode;
            return .{
                .path = self.path_buf[0..full_len],
                .oid = oid,
                .mode = mode,
            };
        }
        return null;
    }
};

fn findTreeSpace(rest: []const u8) ?usize {
    const limit = @min(rest.len, 8);
    var i: usize = 0;
    while (i < limit) : (i += 1) {
        if (rest[i] == ' ') return i;
    }
    return null;
}

fn parseOctalModeSlow(bytes: []const u8) !u32 {
    if (bytes.len == 0 or bytes.len > 7) return error.InvalidTree;
    var val: u32 = 0;
    for (bytes) |ch| {
        if (ch < '0' or ch > '7') return error.InvalidTree;
        val = (val << 3) | @as(u32, ch - '0');
    }
    return val;
}

inline fn parseOctalMode(bytes: []const u8) !u32 {
    const native = comptime @import("builtin").cpu.arch.endian();
    const k_1006 = comptime readIntFast(u32, "1006", native);
    const k_1007 = comptime readIntFast(u32, "1007", native);
    const k_1200 = comptime readIntFast(u32, "1200", native);
    const k_1600 = comptime readIntFast(u32, "1600", native);
    const k_4000 = comptime readIntFast(u32, "4000", native);
    const k_44 = comptime readIntFast(u16, "44", native);
    const k_55 = comptime readIntFast(u16, "55", native);
    const k_00 = comptime readIntFast(u16, "00", native);
    if (bytes.len == 6) {
        const hi4 = readIntFast(u32, bytes[0..4], native);
        const lo2 = readIntFast(u16, bytes[4..6], native);
        if (hi4 == k_1006 and lo2 == k_44) return 0o100644;
        if (hi4 == k_1007 and lo2 == k_55) return 0o100755;
        if (hi4 == k_1200 and lo2 == k_00) return 0o120000;
        if (hi4 == k_1600 and lo2 == k_00) return 0o160000;
    } else if (bytes.len == 5) {
        if (readIntFast(u32, bytes[0..4], native) == k_4000 and bytes[4] == '0') {
            return 0o40000;
        }
    }
    return parseOctalModeSlow(bytes);
}

const quote_lut_ascii: [256]u8 = blk: {
    var t: [256]u8 = @splat(0);
    for (0..256) |i| {
        if (i < 32 or i == 127 or i >= 128 or i == '\\' or i == '"') t[i] = 1;
    }
    break :blk t;
};

const quote_lut_utf8: [256]u8 = blk: {
    var t: [256]u8 = @splat(0);
    for (0..256) |i| {
        if (i < 32 or i == 127 or i == '\\' or i == '"') t[i] = 1;
    }
    break :blk t;
};

pub fn pathNeedsQuote(path: []const u8, quote_path: bool, quote_space: bool) bool {
    if (path.len >= 16) {
        const v_32: @Vector(16, u8) = @splat(32);
        const v_127: @Vector(16, u8) = @splat(127);
        const v_bslash: @Vector(16, u8) = @splat('\\');
        const v_quote: @Vector(16, u8) = @splat('"');
        var i: usize = 0;
        const limit = path.len - 16;
        while (i < limit) : (i += 16) {
            const v: @Vector(16, u8) = path[i..][0..16].*;
            const lo_mask = if (quote_space) (v <= v_32) else (v < v_32);
            const hi_mask = if (quote_path) (v >= v_127) else (v == v_127);
            const bad = lo_mask | hi_mask | (v == v_bslash) | (v == v_quote);
            if (@reduce(.Or, bad)) return true;
        }
        const tail: @Vector(16, u8) = path[limit..][0..16].*;
        const lo_t = if (quote_space) (tail <= v_32) else (tail < v_32);
        const hi_t = if (quote_path) (tail >= v_127) else (tail == v_127);
        return @reduce(.Or, lo_t | hi_t | (tail == v_bslash) | (tail == v_quote));
    }
    if (path.len >= 8) {
        const v_32: @Vector(8, u8) = @splat(32);
        const v_127: @Vector(8, u8) = @splat(127);
        const v_bslash: @Vector(8, u8) = @splat('\\');
        const v_quote: @Vector(8, u8) = @splat('"');
        const head: @Vector(8, u8) = path[0..8].*;
        const tail: @Vector(8, u8) = path[path.len - 8 ..][0..8].*;
        const lo_h = if (quote_space) (head <= v_32) else (head < v_32);
        const hi_h = if (quote_path) (head >= v_127) else (head == v_127);
        const lo_t = if (quote_space) (tail <= v_32) else (tail < v_32);
        const hi_t = if (quote_path) (tail >= v_127) else (tail == v_127);
        return @reduce(.Or, lo_h | hi_h | (head == v_bslash) | (head == v_quote) |
            lo_t | hi_t | (tail == v_bslash) | (tail == v_quote));
    }
    const lut = if (quote_path) &quote_lut_ascii else &quote_lut_utf8;
    var mask: u8 = 0;
    for (path) |b| {
        mask |= lut[b] | @as(u8, @intFromBool(quote_space and b == 32));
    }
    return mask != 0;
}

fn writeQuotedPath(out: *std.Io.Writer, path: []const u8, quote_path: bool, quote_space: bool) !void {
    if (!pathNeedsQuote(path, quote_path, quote_space)) return out.writeAll(path);
    try out.writeByte('"');
    for (path) |byte| switch (byte) {
        '\\' => try out.writeAll("\\\\"),
        '"' => try out.writeAll("\\\""),
        7 => try out.writeAll("\\a"),
        8 => try out.writeAll("\\b"),
        9 => try out.writeAll("\\t"),
        10 => try out.writeAll("\\n"),
        11 => try out.writeAll("\\v"),
        12 => try out.writeAll("\\f"),
        13 => try out.writeAll("\\r"),
        else => if (byte < 32 or byte == 127 or (quote_path and byte >= 128))
            try out.print("\\{o:0>3}", .{byte})
        else
            try out.writeByte(byte),
    };
    try out.writeByte('"');
}

const LsTreeRootEntry = struct {
    parent_name: []const u8,
    name: []const u8,
    oid: objects.Oid,
    mode: u32,
    needs_quote: bool,
    sub_idx: ?usize,
};

const LsTreeSubTask = struct {
    parent_name: []const u8,
    name: []const u8,
    oid: objects.Oid,
    needs_quote: bool,
};

const LsTreeOutputSpan = struct {
    worker_id: u8 = 0,
    start: usize = 0,
    len: usize = 0,
};

const LsTreeWorkContext = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    git: std.Io.Dir,
    common: std.Io.Dir,
    tasks: []const LsTreeSubTask,
    outputs: []LsTreeOutputSpan,
    worker_bufs: *[2]std.ArrayList(u8),
    name_only: bool,
    quote_path: bool,
    nul_terminated: bool,
    next_task: std.atomic.Value(usize),
};

const LsTreeSink = union(enum) {
    writer: *FastOut,
    list: struct {
        allocator: std.mem.Allocator,
        buf: *std.ArrayList(u8),
    },

    inline fn writeAll(self: *const LsTreeSink, data: []const u8) !void {
        switch (self.*) {
            .writer => |w| try w.writeAll(data),
            .list => |l| {
                try l.buf.ensureUnusedCapacity(l.allocator, data.len);
                const start = l.buf.items.len;
                l.buf.items.len = start + data.len;
                objects.copyBytes(l.buf.items[start..][0..data.len], data);
            },
        }
    }

    fn writeFormattedEntry(
        self: *const LsTreeSink,
        mode: u32,
        oid: objects.Oid,
        path: []const u8,
        entry_needs_quote: bool,
        name_only: bool,
        quote_path: bool,
        nul_terminated: bool,
    ) !void {
        const term: u8 = if (nul_terminated) 0 else '\n';
        if (!name_only and (nul_terminated or !entry_needs_quote)) {
            const prefix: []const u8 = switch (mode) {
                0o100644 => "100644 blob ",
                0o100755 => "100755 blob ",
                0o120000 => "120000 blob ",
                0o40000 => "040000 tree ",
                0o160000 => "160000 commit ",
                else => return error.InvalidTree,
            };
            const total_len = prefix.len + 40 + 1 + path.len + 1;
            switch (self.*) {
                .list => |l| {
                    try l.buf.ensureUnusedCapacity(l.allocator, total_len);
                    const start = l.buf.items.len;
                    l.buf.items.len = start + total_len;
                    const dst = l.buf.items[start..][0..total_len];
                    objects.copyBytes(dst[0..prefix.len], prefix);
                    objects.formatOidInto(oid, dst[prefix.len..][0..40]);
                    dst[prefix.len + 40] = '\t';
                    objects.copyBytes(dst[prefix.len + 41 ..][0..path.len], path);
                    dst[prefix.len + 41 + path.len] = term;
                    return;
                },
                .writer => |w| {
                    const hex = objects.formatOid(oid);
                    try w.writeAll(prefix);
                    try w.writeAll(&hex);
                    try w.writeAll("\t");
                    try w.writeAll(path);
                    const t: [1]u8 = .{term};
                    try w.writeAll(&t);
                    return;
                },
            }
        }
        switch (self.*) {
            .writer => |w| {
                try w.flush();
                try writeLsTreeEntry(w.writer, mode, oid, path, entry_needs_quote, name_only, quote_path, nul_terminated);
            },
            .list => |l| {
                var tmp_buf: [16480]u8 = undefined;
                var fixed = std.Io.Writer.fixed(&tmp_buf);
                try writeLsTreeEntry(&fixed, mode, oid, path, entry_needs_quote, name_only, quote_path, nul_terminated);
                const written = fixed.buffered();
                try l.buf.ensureUnusedCapacity(l.allocator, written.len);
                const start = l.buf.items.len;
                l.buf.items.len = start + written.len;
                objects.copyBytes(l.buf.items[start..][0..written.len], written);
            },
        }
    }
};

fn writeLsTreeEntry(
    writer: *std.Io.Writer,
    mode: u32,
    oid: objects.Oid,
    path: []const u8,
    entry_needs_quote: bool,
    name_only: bool,
    quote_path: bool,
    nul_terminated: bool,
) !void {
    const kind_str: []const u8 = switch (mode) {
        0o40000 => "tree",
        0o100644, 0o100755, 0o120000 => "blob",
        0o160000 => "commit",
        else => return error.InvalidTree,
    };
    const term: u8 = if (nul_terminated) 0 else '\n';
    if (name_only) {
        if (nul_terminated or !entry_needs_quote) {
            try writer.writeAll(path);
            try writer.writeByte(term);
        } else {
            try writeQuotedPath(writer, path, quote_path, false);
            try writer.writeByte('\n');
        }
    } else {
        const hex = objects.formatOid(oid);
        try writer.print("{o:0>6} {s} {s}\t", .{ mode, kind_str, &hex });
        if (nul_terminated or !entry_needs_quote) {
            try writer.writeAll(path);
            try writer.writeByte(term);
        } else {
            try writeQuotedPath(writer, path, quote_path, false);
            try writer.writeByte('\n');
        }
    }
}

fn streamLsTreeSubtree(
    repo: Repo,
    root_data: []u8,
    prefix: []const u8,
    prefix_needs_quote: bool,
    recursive: bool,
    name_only: bool,
    quote_path: bool,
    nul_terminated: bool,
    sink: *const LsTreeSink,
    visited: *usize,
) !void {
    const Frame = struct {
        data: []u8,
        offset: usize,
        prefix_len: usize,
        prefix_needs_quote: bool,
    };

    var frames: [DirCache.max_depth]Frame = undefined;
    var depth: usize = 1;
    frames[0] = .{
        .data = root_data,
        .offset = 0,
        .prefix_len = prefix.len,
        .prefix_needs_quote = prefix_needs_quote,
    };
    defer {
        while (depth > 1) {
            depth -= 1;
            repo.allocator.free(frames[depth].data);
        }
    }

    if (prefix.len > 4096) return error.UnsafeTreePath;
    var path_buf: [4097]u8 = undefined;
    objects.copyBytes(path_buf[0..prefix.len], prefix);
    const term: u8 = if (nul_terminated) 0 else '\n';

    while (depth > 0) {
        const top = &frames[depth - 1];
        if (top.offset >= top.data.len) {
            if (depth > 1) repo.allocator.free(top.data);
            depth -= 1;
            continue;
        }
        visited.* += 1;
        if (visited.* > max_entries) return error.TooManyFiles;

        const rest = top.data[top.offset..];
        const space = findTreeSpace(rest) orelse return error.InvalidTree;
        const zero = std.mem.findScalarPos(u8, rest, space + 1, 0) orelse return error.InvalidTree;
        if (rest.len - zero - 1 < 20) return error.InvalidTree;
        const mode = try parseOctalMode(rest[0..space]);
        const name = rest[space + 1 .. zero];
        const oid: objects.Oid = rest[zero + 1 ..][0..20].*;
        top.offset += zero + 21;

        const extra_slash: usize = if (top.prefix_len > 0) 1 else 0;
        const name_part = try std.math.add(usize, extra_slash, name.len);
        const full_len = try std.math.add(usize, top.prefix_len, name_part);
        if (full_len > 4096) return error.UnsafeTreePath;
        if (extra_slash == 1) path_buf[top.prefix_len] = '/';
        objects.copyBytes(path_buf[top.prefix_len + extra_slash ..][0..name.len], name);
        const full_path = path_buf[0..full_len];
        const entry_needs_quote = if (nul_terminated)
            false
        else
            (top.prefix_needs_quote or pathNeedsQuote(name, quote_path, false));

        if (recursive and mode == 0o40000) {
            if (depth >= DirCache.max_depth) return error.PathTooDeep;
            const child_obj = try repo.object(oid);
            if (child_obj.kind != .tree) {
                repo.allocator.free(child_obj.data);
                return error.InvalidTree;
            }
            frames[depth] = .{
                .data = child_obj.data,
                .offset = 0,
                .prefix_len = full_len,
                .prefix_needs_quote = entry_needs_quote,
            };
            depth += 1;
            continue;
        }

        if (name_only and !entry_needs_quote) {
            path_buf[full_len] = term;
            try sink.writeAll(path_buf[0 .. full_len + 1]);
        } else {
            try sink.writeFormattedEntry(mode, oid, full_path, entry_needs_quote, name_only, quote_path, nul_terminated);
        }
    }
}

fn formatTwoPartPath(buf: *[4096]u8, parent_name: []const u8, name: []const u8) ![]const u8 {
    if (parent_name.len == 0) {
        if (name.len > buf.len) return error.UnsafeTreePath;
        return name;
    }
    const total = try std.math.add(usize, try std.math.add(usize, parent_name.len, 1), name.len);
    if (total > buf.len) return error.UnsafeTreePath;
    objects.copyBytes(buf[0..parent_name.len], parent_name);
    buf[parent_name.len] = '/';
    objects.copyBytes(buf[parent_name.len + 1 ..][0..name.len], name);
    return buf[0..total];
}

fn lsTreeWorkerRun(ctx: *LsTreeWorkContext, repo: Repo, worker_id: u8, visited: *usize) !void {
    const out_buf = &ctx.worker_bufs[worker_id];
    var sink: LsTreeSink = .{ .list = .{ .allocator = ctx.allocator, .buf = out_buf } };
    var prefix_buf: [4096]u8 = undefined;
    for (0..ctx.tasks.len) |_| {
        const idx = ctx.next_task.fetchAdd(1, .seq_cst);
        if (idx >= ctx.tasks.len) break;
        const task = ctx.tasks[idx];
        const prefix = try formatTwoPartPath(&prefix_buf, task.parent_name, task.name);
        const obj = try repo.object(task.oid);
        defer repo.allocator.free(obj.data);
        if (obj.kind != .tree) return error.InvalidTree;
        const start = out_buf.items.len;
        try streamLsTreeSubtree(
            repo,
            obj.data,
            prefix,
            task.needs_quote,
            true,
            ctx.name_only,
            ctx.quote_path,
            ctx.nul_terminated,
            &sink,
            visited,
        );
        ctx.outputs[idx] = .{
            .worker_id = worker_id,
            .start = start,
            .len = out_buf.items.len - start,
        };
    }
}

fn lsTreeBgWorkerRun(ctx: *LsTreeWorkContext, visited: *usize) !void {
    var worker_packs: pack.Cache = .init;
    defer worker_packs.deinit(ctx.allocator, ctx.io);
    const worker_repo: Repo = .{
        .allocator = ctx.allocator,
        .io = ctx.io,
        .dir = ctx.dir,
        .git = ctx.git,
        .common = ctx.common,
        .packs = &worker_packs,
        .cg = null,
    };
    try lsTreeWorkerRun(ctx, worker_repo, 1, visited);
}

/// Streams `ls-tree` output directly to `writer` using a bounded stack and fixed path buffer
/// without building an intermediate entry slice or allocating per-file strings.
pub fn streamLsTree(
    repo: Repo,
    tree_oid: objects.Oid,
    recursive: bool,
    name_only: bool,
    quote_path: bool,
    nul_terminated: bool,
    writer: *std.Io.Writer,
) !void {
    const root_obj = try repo.object(tree_oid);
    defer repo.allocator.free(root_obj.data);
    if (root_obj.kind != .tree) return error.InvalidTree;

    if (!recursive or repo.objects_dir != null or repo.alt_objects != null) {
        var fast_out: FastOut = .{ .writer = writer };
        var sink: LsTreeSink = .{ .writer = &fast_out };
        var visited: usize = 0;
        try streamLsTreeSubtree(repo, root_obj.data, "", recursive, false, name_only, quote_path, nul_terminated, &sink, &visited);
        try fast_out.flush();
        return;
    }

    // Expand root (and level-1 subtrees when root has <= 64 subdirs) for balanced 2-way work-stealing
    // even on skewed monorepos like nixpkgs (pkgs/) or openjdk (src/, test/).
    var emit_entries: std.ArrayList(LsTreeRootEntry) = .empty;
    defer emit_entries.deinit(repo.allocator);
    var sub_tasks: std.ArrayList(LsTreeSubTask) = .empty;
    defer sub_tasks.deinit(repo.allocator);
    var level1_bufs: std.ArrayList([]u8) = .empty;
    defer {
        for (level1_bufs.items) |buf| repo.allocator.free(buf);
        level1_bufs.deinit(repo.allocator);
    }

    var parse_ok = true;
    var root_dir_count: usize = 0;
    {
        var scan: usize = 0;
        while (scan < root_obj.data.len) {
            const rest = root_obj.data[scan..];
            const space = findTreeSpace(rest) orelse {
                parse_ok = false;
                break;
            };
            const zero = std.mem.findScalarPos(u8, rest, space + 1, 0) orelse {
                parse_ok = false;
                break;
            };
            if (rest.len - zero - 1 < 20) {
                parse_ok = false;
                break;
            }
            const mode = parseOctalMode(rest[0..space]) catch {
                parse_ok = false;
                break;
            };
            if (mode == 0o40000) root_dir_count += 1;
            scan += zero + 21;
        }
    }

    const expand_level1 = parse_ok and root_dir_count > 0 and root_dir_count <= 64;
    var offset: usize = 0;
    while (parse_ok and offset < root_obj.data.len) {
        if (emit_entries.items.len >= max_entries) return error.TooManyFiles;
        const rest = root_obj.data[offset..];
        const space = findTreeSpace(rest) orelse {
            parse_ok = false;
            break;
        };
        const zero = std.mem.findScalarPos(u8, rest, space + 1, 0) orelse {
            parse_ok = false;
            break;
        };
        if (rest.len - zero - 1 < 20) {
            parse_ok = false;
            break;
        }
        const mode = parseOctalMode(rest[0..space]) catch {
            parse_ok = false;
            break;
        };
        const name = rest[space + 1 .. zero];
        if (name.len > 4096) return error.UnsafeTreePath;
        const oid: objects.Oid = rest[zero + 1 ..][0..20].*;
        offset += zero + 21;
        const needs_quote = if (nul_terminated) false else pathNeedsQuote(name, quote_path, false);

        if (mode == 0o40000 and expand_level1) {
            try level1_bufs.ensureUnusedCapacity(repo.allocator, 1);
            const child_obj = try repo.object(oid);
            if (child_obj.kind != .tree) {
                repo.allocator.free(child_obj.data);
                return error.InvalidTree;
            }
            level1_bufs.appendAssumeCapacity(child_obj.data);
            var c_off: usize = 0;
            while (c_off < child_obj.data.len) {
                if (emit_entries.items.len >= max_entries) return error.TooManyFiles;
                const c_rest = child_obj.data[c_off..];
                const c_space = findTreeSpace(c_rest) orelse {
                    parse_ok = false;
                    break;
                };
                const c_zero = std.mem.findScalarPos(u8, c_rest, c_space + 1, 0) orelse {
                    parse_ok = false;
                    break;
                };
                if (c_rest.len - c_zero - 1 < 20) {
                    parse_ok = false;
                    break;
                }
                const c_mode = parseOctalMode(c_rest[0..c_space]) catch {
                    parse_ok = false;
                    break;
                };
                const c_name = c_rest[c_space + 1 .. c_zero];
                if (try std.math.add(usize, try std.math.add(usize, name.len, 1), c_name.len) > 4096) {
                    return error.UnsafeTreePath;
                }
                const c_oid: objects.Oid = c_rest[c_zero + 1 ..][0..20].*;
                c_off += c_zero + 21;
                const c_needs_quote = if (nul_terminated)
                    false
                else
                    (needs_quote or pathNeedsQuote(c_name, quote_path, false));
                var c_sub_idx: ?usize = null;
                if (c_mode == 0o40000) {
                    c_sub_idx = sub_tasks.items.len;
                    try sub_tasks.append(repo.allocator, .{
                        .parent_name = name,
                        .name = c_name,
                        .oid = c_oid,
                        .needs_quote = c_needs_quote,
                    });
                }
                try emit_entries.append(repo.allocator, .{
                    .parent_name = name,
                    .name = c_name,
                    .oid = c_oid,
                    .mode = c_mode,
                    .needs_quote = c_needs_quote,
                    .sub_idx = c_sub_idx,
                });
            }
            continue;
        }

        var sub_idx: ?usize = null;
        if (mode == 0o40000) {
            sub_idx = sub_tasks.items.len;
            try sub_tasks.append(repo.allocator, .{
                .parent_name = "",
                .name = name,
                .oid = oid,
                .needs_quote = needs_quote,
            });
        }
        try emit_entries.append(repo.allocator, .{
            .parent_name = "",
            .name = name,
            .oid = oid,
            .mode = mode,
            .needs_quote = needs_quote,
            .sub_idx = sub_idx,
        });
    }

    if (!parse_ok or sub_tasks.items.len < 4) {
        var fast_out: FastOut = .{ .writer = writer };
        var sink: LsTreeSink = .{ .writer = &fast_out };
        var visited: usize = 0;
        try streamLsTreeSubtree(repo, root_obj.data, "", false, true, name_only, quote_path, nul_terminated, &sink, &visited);
        try fast_out.flush();
        return;
    }

    const outputs = try repo.allocator.alloc(LsTreeOutputSpan, sub_tasks.items.len);
    @memset(outputs, .{});
    defer repo.allocator.free(outputs);

    var worker_bufs: [2]std.ArrayList(u8) = .{ .empty, .empty };
    defer {
        worker_bufs[0].deinit(repo.allocator);
        worker_bufs[1].deinit(repo.allocator);
    }

    var ctx: LsTreeWorkContext = .{
        .allocator = repo.allocator,
        .io = repo.io,
        .dir = repo.dir,
        .git = repo.git,
        .common = repo.common,
        .tasks = sub_tasks.items,
        .outputs = outputs,
        .worker_bufs = &worker_bufs,
        .name_only = name_only,
        .quote_path = quote_path,
        .nul_terminated = nul_terminated,
        .next_task = std.atomic.Value(usize).init(0),
    };

    var main_visited: usize = emit_entries.items.len;
    var bg_visited: usize = 0;
    var worker = repo.io.async(lsTreeBgWorkerRun, .{ &ctx, &bg_visited });
    const main_res = lsTreeWorkerRun(&ctx, repo, 0, &main_visited);
    const bg_res = worker.await(repo.io);
    try main_res;
    try bg_res;
    if (try std.math.add(usize, main_visited, bg_visited) > max_entries) return error.TooManyFiles;

    var fast_out: FastOut = .{ .writer = writer };
    var leaf_buf: [4096]u8 = undefined;
    for (emit_entries.items) |entry| {
        if (entry.sub_idx) |si| {
            const span = outputs[si];
            try fast_out.writeAll(worker_bufs[span.worker_id].items[span.start..][0..span.len]);
        } else {
            try fast_out.flush();
            const full_path = try formatTwoPartPath(&leaf_buf, entry.parent_name, entry.name);
            try writeLsTreeEntry(writer, entry.mode, entry.oid, full_path, entry.needs_quote, name_only, quote_path, nul_terminated);
        }
    }
    try fast_out.flush();
}

pub const Parent = struct {
    dir: std.Io.Dir,
    name: []const u8,
};

/// Opens each parent separately without following symlinks. Caller closes dir.
pub fn parent(repo: Repo, path: []const u8, create: bool) !Parent {
    if (!validPath(path)) return error.UnsafeTreePath;
    var dir = try repo.dir.openDir(repo.io, ".", .{});
    errdefer dir.close(repo.io);
    var parts = std.mem.splitScalar(u8, path, '/');
    var name = parts.next() orelse return error.UnsafeTreePath;
    while (parts.next()) |next| {
        if (create) dir.createDir(repo.io, name, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        const child = try dir.openDir(repo.io, name, .{ .follow_symlinks = false });
        dir.close(repo.io);
        // misra-lint: allow use_after_close This assigns the newly opened child handle; it does not use the closed parent.
        dir = child;
        name = next;
    }
    return .{ .dir = dir, .name = name };
}

/// Bounded stack of open worktree directory handles (never follows symlinks).
/// Reuses open parent handles across sorted paths.
pub const DirCache = struct {
    pub const max_depth: usize = 256;

    const Frame = struct {
        dir: std.Io.Dir,
        prefix_len: usize,
    };

    io: std.Io,
    root: std.Io.Dir,
    path_buf: [4096]u8 = undefined,
    path_len: usize = 0,
    frames: [max_depth]Frame = undefined,
    depth: usize = 0,

    pub fn init(repo: Repo) DirCache {
        return .{
            .io = repo.io,
            .root = repo.dir,
        };
    }

    pub fn deinit(self: *DirCache) void {
        while (self.depth > 0) {
            self.depth -= 1;
            self.frames[self.depth].dir.close(self.io);
        }
        self.path_len = 0;
    }

    pub fn clear(self: *DirCache) void {
        self.deinit();
    }

    /// Resolves parent directory for `path` without following symlinks.
    /// Returned `dir` handle is borrowed from `self` until the next `resolveParent` or `deinit`.
    pub fn resolveParent(self: *DirCache, path: []const u8) !Parent {
        if (!validPath(path)) return error.UnsafeTreePath;
        const last_slash = std.mem.findScalarLast(u8, path, '/') orelse {
            return .{ .dir = self.root, .name = path };
        };
        const dir_path = path[0..last_slash];
        const name = path[last_slash + 1 ..];

        while (self.depth > 0) {
            const top = self.frames[self.depth - 1];
            if (dir_path.len >= top.prefix_len and
                std.mem.eql(u8, dir_path[0..top.prefix_len], self.path_buf[0..top.prefix_len]) and
                (dir_path.len == top.prefix_len or dir_path[top.prefix_len] == '/'))
            {
                break;
            }
            self.depth -= 1;
            self.frames[self.depth].dir.close(self.io);
        }
        self.path_len = if (self.depth > 0) self.frames[self.depth - 1].prefix_len else 0;

        if (self.path_len == dir_path.len) {
            return .{ .dir = self.frames[self.depth - 1].dir, .name = name };
        }

        const rest = if (self.path_len == 0) dir_path else dir_path[self.path_len + 1 ..];
        var parts = std.mem.splitScalar(u8, rest, '/');
        while (parts.next()) |part| {
            if (self.depth >= max_depth) return error.PathTooDeep;
            const current_dir = if (self.depth == 0) self.root else self.frames[self.depth - 1].dir;
            const child = try current_dir.openDir(self.io, part, .{ .follow_symlinks = false });
            errdefer child.close(self.io);
            const extra_slash: usize = if (self.path_len > 0) 1 else 0;
            const next_len = try std.math.add(usize, self.path_len, extra_slash + part.len);
            if (next_len > self.path_buf.len) return error.UnsafeTreePath;
            if (extra_slash == 1) {
                self.path_buf[self.path_len] = '/';
                self.path_len += 1;
            }
            @memcpy(self.path_buf[self.path_len..][0..part.len], part);
            self.path_len += part.len;
            self.frames[self.depth] = .{ .dir = child, .prefix_len = self.path_len };
            self.depth += 1;
        }
        return .{ .dir = self.frames[self.depth - 1].dir, .name = name };
    }
};

fn hashOpenFile(io: std.Io, file: std.Io.File, expected_size: u64) !objects.Oid {
    if (expected_size > objects.max_object_bytes) return error.ObjectTooLarge;
    var header_buf: [64]u8 = undefined;
    const header = try std.mem.print(&header_buf, "blob {d}\x00", .{expected_size});
    var sha = std.crypto.hash.Sha1.init(.{});
    sha.update(header);

    var read_buf: [16384]u8 = undefined;
    var total_read: u64 = 0;
    var zero_reads: usize = 0;
    while (total_read <= expected_size) {
        const n = file.readStreaming(io, &.{&read_buf}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) {
            zero_reads += 1;
            if (zero_reads >= 16) return error.InputOutput;
            continue;
        }
        zero_reads = 0;
        total_read = try std.math.add(u64, total_read, n);
        if (total_read > objects.max_object_bytes) return error.ObjectTooLarge;
        sha.update(read_buf[0..n]);
    }
    if (total_read != expected_size) return error.InvalidObject;
    return sha.finalResult();
}

fn statMatchesEntry(stat: std.Io.File.Stat, entry: Entry, mode: u32, index_mtime_ns: ?i96) bool {
    if (!entry.has_stat) return false;
    if (entry.mode != mode) return false;
    if (stat.size != entry.file_size) return false;
    if (entry.ino != 0 and @as(u32, @truncate(stat.inode)) != entry.ino) return false;
    const idx_ns = index_mtime_ns orelse return false;
    if (stat.mtime.nanoseconds < 0 or idx_ns <= 0) return false;
    if (stat.mtime.nanoseconds >= idx_ns) return false;

    const u_ns = std.math.cast(u96, stat.mtime.nanoseconds) orelse return false;
    const sec = u_ns / std.time.ns_per_s;
    const nsec = u_ns % std.time.ns_per_s;
    if (sec != entry.mtime_sec) return false;
    if (entry.mtime_nsec != 0) {
        return nsec == entry.mtime_nsec;
    }
    const u_idx_ns = std.math.cast(u96, idx_ns) orelse return false;
    const idx_sec = u_idx_ns / std.time.ns_per_s;
    return sec < idx_sec;
}

fn modeFromStat(stat: std.Io.File.Stat) ?u32 {
    return switch (stat.kind) {
        .sym_link => 0o120000,
        .file => if ((stat.permissions.toMode() & 0o111) != 0) @as(u32, 0o100755) else @as(u32, 0o100644),
        .block_device, .character_device, .directory, .named_pipe, .unix_domain_socket, .whiteout, .door, .event_port, .unknown => null,
    };
}

pub const FastStat = struct {
    kind: std.Io.File.Kind,
    mode: u32,
    size: u64,
    inode: u64,
    mtime_sec: i64,
    mtime_nsec: u32,
};

pub fn statFastInDir(io: std.Io, dir: std.Io.Dir, name: []const u8) !?FastStat {
    if (@import("builtin").os.tag == .linux and name.len < 256) {
        var name_buf: [256]u8 = undefined;
        @memcpy(name_buf[0..name.len], name);
        name_buf[name.len] = 0;
        const name_z: [*:0]const u8 = name_buf[0..name.len :0];
        var stx: std.os.linux.Statx = undefined;
        const rc = std.os.linux.statx(
            dir.handle,
            name_z,
            std.os.linux.AT.SYMLINK_NOFOLLOW,
            .{ .TYPE = true, .MODE = true, .INO = true, .SIZE = true, .MTIME = true },
            &stx,
        );
        switch (std.os.linux.errno(rc)) {
            .SUCCESS => {
                const file_type = stx.mode & std.os.linux.S.IFMT;
                const kind: std.Io.File.Kind = switch (file_type) {
                    std.os.linux.S.IFREG => .file,
                    std.os.linux.S.IFLNK => .sym_link,
                    std.os.linux.S.IFDIR => .directory,
                    else => .unknown,
                };
                const mode: u32 = switch (kind) {
                    .sym_link => 0o120000,
                    .file => if ((stx.mode & 0o111) != 0) 0o100755 else 0o100644,
                    .block_device, .character_device, .directory, .named_pipe, .unix_domain_socket, .whiteout, .door, .event_port, .unknown => 0,
                };
                return .{
                    .kind = kind,
                    .mode = mode,
                    .size = stx.size,
                    .inode = stx.ino,
                    .mtime_sec = stx.mtime.sec,
                    .mtime_nsec = stx.mtime.nsec,
                };
            },
            .NOENT => return null,
            .NOSYS, .INTR => {},
            else => return error.InputOutput,
        }
    }
    const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    const ns = stat.mtime.nanoseconds;
    const sec: i64 = if (ns >= 0) @intCast(@divTrunc(@as(u96, @intCast(ns)), std.time.ns_per_s)) else -1;
    const nsec: u32 = if (ns >= 0) @intCast(@rem(@as(u96, @intCast(ns)), std.time.ns_per_s)) else 0;
    return .{
        .kind = stat.kind,
        .mode = modeFromStat(stat) orelse 0,
        .size = stat.size,
        .inode = stat.inode,
        .mtime_sec = sec,
        .mtime_nsec = nsec,
    };
}

pub fn fastStatMatchesEntry(stat: FastStat, entry: Entry, mode: u32, index_mtime_ns: ?i96) bool {
    if (!entry.has_stat) return false;
    if (entry.mode != mode) return false;
    if (stat.size != entry.file_size) return false;
    if (entry.ino != 0 and @as(u32, @truncate(stat.inode)) != entry.ino) return false;
    if (stat.mtime_sec < 0) return false;
    if (stat.mtime_sec != @as(i64, entry.mtime_sec)) return false;
    if (entry.mtime_nsec != 0 and stat.mtime_nsec != entry.mtime_nsec) return false;
    const idx_ns = index_mtime_ns orelse return false;
    if (idx_ns <= 0) return false;
    const stat_ns: i96 = @as(i96, stat.mtime_sec) * std.time.ns_per_s + @as(i96, stat.mtime_nsec);
    if (stat_ns >= idx_ns) return false;
    if (entry.mtime_nsec == 0) {
        const sec_end: i96 = (@as(i96, entry.mtime_sec) + 1) * std.time.ns_per_s;
        return sec_end <= idx_ns;
    }
    return true;
}

pub noinline fn hashWorktreeEntry(io: std.Io, dir: std.Io.Dir, name: []const u8, stat: FastStat) !objects.Oid {
    if (stat.kind == .sym_link) {
        var link_buf: [4096]u8 = undefined;
        const length = try dir.readLink(io, name, &link_buf);
        return objects.hash(.blob, link_buf[0..length]);
    }
    const file = try dir.openFile(io, name, .{});
    defer file.close(io);
    return hashOpenFile(io, file, stat.size);
}

/// Returns a tracked-only worktree scanner parameterized by `Pathspecs` with a concrete
/// `scanRange` function suitable for `std.Io.async`.
/// Resolves a populated submodule's HEAD. An uninitialized directory has no HEAD.
pub fn gitlinkHead(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, name: []const u8) !?objects.Oid {
    const child = dir.openDir(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.SymLinkLoop => return null,
        else => return err,
    };
    defer child.close(io);
    _ = child.statFile(io, ".git", .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try child.realPath(io, &path);
    const nested = try Repo.open(allocator, io, path[0..length]);
    defer nested.close();
    return try nested.resolveExactRef("HEAD");
}

pub fn gitlinkMatches(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, name: []const u8, entry: Entry) !bool {
    if (entry.ignoresWorktree()) return true;
    const oid = (try gitlinkHead(allocator, io, dir, name)) orelse return true;
    return std.mem.eql(u8, &oid, &entry.oid);
}

pub fn TrackedScanner(comptime Pathspecs: type) type {
    return struct {
        /// Scans `entries` against the worktree using a cached `DirCache` and direct `statx`,
        /// writing `' '` (clean or not compared), `'M'` (modified), `'T'` (typechange), or `'D'` (deleted) into `out_status[i]`.
        /// Entries rejected by `pathspecs.matches(entry.path)` are skipped.
        pub fn scanRange(
            repo: Repo,
            entries: []const Entry,
            out_status: []u8,
            index_mtime_ns: ?i96,
            pathspecs: *const Pathspecs,
        ) !void {
            if (entries.len != out_status.len) return error.InvalidArguments;
            var dir_cache = DirCache.init(repo);
            defer dir_cache.deinit();

            for (entries, 0..) |entry, i| {
                if (pathspecs.len > 0 and !try pathspecs.matches(entry.path)) continue;
                if (entry.ignoresWorktree()) {
                    out_status[i] = ' ';
                    continue;
                }
                const p = dir_cache.resolveParent(entry.path) catch |err| switch (err) {
                    error.FileNotFound, error.NotDir, error.SymLinkLoop => {
                        out_status[i] = 'D';
                        continue;
                    },
                    else => return err,
                };
                const stat = (try statFastInDir(repo.io, p.dir, p.name)) orelse {
                    out_status[i] = 'D';
                    continue;
                };
                if (entry.mode == 0o160000 and stat.kind == .directory) {
                    out_status[i] = if (try gitlinkMatches(repo.allocator, repo.io, p.dir, p.name, entry)) ' ' else 'M';
                    continue;
                }
                if (stat.mode == 0) {
                    out_status[i] = 'D';
                    continue;
                }
                const mode = stat.mode;
                if ((mode & 0o170000) != (entry.mode & 0o170000)) {
                    out_status[i] = 'T';
                    continue;
                }
                if (mode != entry.mode) {
                    out_status[i] = 'M';
                    continue;
                }
                if ((stat.kind == .file or stat.kind == .sym_link) and fastStatMatchesEntry(stat, entry, mode, index_mtime_ns)) {
                    out_status[i] = ' ';
                    continue;
                }
                const oid = try hashWorktreeEntry(repo.io, p.dir, p.name, stat);
                out_status[i] = if (std.mem.eql(u8, &oid, &entry.oid)) ' ' else 'M';
            }
        }
    };
}

/// Inspects a worktree entry using a shared `DirCache` and optional index mtime for stat-cache hits.
/// When `entry.has_stat` matches `(mode, mtime, size, ino)` and is strictly older than `index_mtime_ns`,
/// returns `entry.oid` without opening or hashing the file.
/// A skip-worktree or assume-valid entry counts as unchanged.
pub fn inspectEntry(repo: Repo, dir_cache: *DirCache, entry: Entry, index_mtime_ns: ?i96) !EntryInspection {
    if (entry.ignoresWorktree()) return .{ .mode = entry.mode, .oid = entry.oid };
    return inspectFile(repo, dir_cache, entry, index_mtime_ns);
}

/// `inspectEntry` for a caller about to overwrite the file: looks at it whatever the index flags say.
pub fn inspectFile(repo: Repo, dir_cache: *DirCache, entry: Entry, index_mtime_ns: ?i96) !EntryInspection {
    const p = dir_cache.resolveParent(entry.path) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.SymLinkLoop => return .{ .mode = null, .oid = null },
        else => return err,
    };
    const stat = (try statFastInDir(repo.io, p.dir, p.name)) orelse return .{ .mode = null, .oid = null };
    if (entry.mode == 0o160000 and stat.kind == .directory) {
        const oid = (try gitlinkHead(repo.allocator, repo.io, p.dir, p.name)) orelse entry.oid;
        return .{ .mode = entry.mode, .oid = oid };
    }
    if (stat.mode == 0) return .{ .mode = null, .oid = null };
    const mode = stat.mode;
    if (stat.kind == .sym_link) {
        if (fastStatMatchesEntry(stat, entry, mode, index_mtime_ns)) {
            return .{ .mode = mode, .oid = entry.oid };
        }
        var buf: [4096]u8 = undefined;
        const length = try p.dir.readLink(repo.io, p.name, &buf);
        return .{ .mode = mode, .oid = try objects.hash(.blob, buf[0..length]) };
    }
    if (fastStatMatchesEntry(stat, entry, mode, index_mtime_ns)) {
        return .{ .mode = mode, .oid = entry.oid };
    }
    const file = try p.dir.openFile(repo.io, p.name, .{});
    defer file.close(repo.io);
    return .{ .mode = mode, .oid = try hashOpenFile(repo.io, file, stat.size) };
}

pub fn worktreeOid(repo: Repo, entry: Entry) !?objects.Oid {
    const p = parent(repo, entry.path, false) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.SymLinkLoop => return null,
        else => return err,
    };
    defer p.dir.close(repo.io);
    const stat = p.dir.statFile(repo.io, p.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    if (stat.kind == .sym_link) {
        var buf: [4096]u8 = undefined;
        const length = try p.dir.readLink(repo.io, p.name, &buf);
        return try objects.hash(.blob, buf[0..length]);
    }
    if (stat.kind != .file) return null;
    const file = try p.dir.openFile(repo.io, p.name, .{});
    defer file.close(repo.io);
    return try hashOpenFile(repo.io, file, stat.size);
}

const IndexWriter = struct {
    io: std.Io,
    file: std.Io.File,
    sha: std.crypto.hash.Sha1,
    buf: [16384]u8,
    len: usize,

    fn init(io: std.Io, file: std.Io.File) IndexWriter {
        return .{
            .io = io,
            .file = file,
            .sha = std.crypto.hash.Sha1.init(.{}),
            .buf = undefined,
            .len = 0,
        };
    }

    fn writeAll(self: *IndexWriter, bytes: []const u8) !void {
        self.sha.update(bytes);
        try self.writeRaw(bytes);
    }

    fn writeRaw(self: *IndexWriter, bytes: []const u8) !void {
        var slice = bytes;
        while (slice.len > 0) {
            if (self.len == self.buf.len) try self.flush();
            const take = @min(slice.len, self.buf.len - self.len);
            @memcpy(self.buf[self.len..][0..take], slice[0..take]);
            self.len += take;
            slice = slice[take..];
        }
    }

    fn flush(self: *IndexWriter) !void {
        if (self.len == 0) return;
        try self.file.writeStreamingAll(self.io, self.buf[0..self.len]);
        self.len = 0;
    }
};

fn splitTimestamp(ns: i96) struct { sec: u32, nsec: u32 } {
    if (ns <= 0) return .{ .sec = 0, .nsec = 0 };
    const u_ns = std.math.cast(u96, ns) orelse return .{ .sec = 0, .nsec = 0 };
    return .{
        .sec = @truncate(u_ns / std.time.ns_per_s),
        .nsec = @truncate(u_ns % std.time.ns_per_s),
    };
}

/// Records times and size of a file that was just written from `entry`, so that later scans need not hash
/// it. Any other file could differ from the entry and would then count as unchanged.
pub fn recordStat(repo: Repo, dir_cache: *DirCache, entry: *Entry) !void {
    const p = try dir_cache.resolveParent(entry.path);
    const stat = try p.dir.statFile(repo.io, p.name, .{ .follow_symlinks = false });
    const ctime = splitTimestamp(stat.ctime.nanoseconds);
    const mtime = splitTimestamp(stat.mtime.nanoseconds);
    entry.ctime_sec = ctime.sec;
    entry.ctime_nsec = ctime.nsec;
    entry.mtime_sec = mtime.sec;
    entry.mtime_nsec = mtime.nsec;
    entry.dev = 0;
    entry.ino = @truncate(stat.inode);
    entry.uid = 0;
    entry.gid = 0;
    entry.file_size = @truncate(stat.size);
    entry.has_stat = true;
}

/// Writes `entries` through `lock` and renames it to the index. An entry without stat data is written
/// without it: the next scan hashes that file.
pub fn writeIndex(repo: Repo, entries: []const Entry, lock: std.Io.File) !void {
    var writer = IndexWriter.init(repo.io, lock);

    var file_header: [12]u8 = undefined;
    const version: u32 = for (entries) |entry| {
        if (entry.extended_flags != 0) break 3;
    } else 2;
    @memcpy(file_header[0..4], "DIRC");
    std.mem.writeInt(u32, file_header[4..8], version, .big);
    const count = std.math.cast(u32, entries.len) orelse return error.TooManyFiles;
    std.mem.writeInt(u32, file_header[8..12], count, .big);
    try writer.writeAll(&file_header);

    const zeros: [8]u8 = @splat(0);
    for (entries) |entry| {
        var header: [62]u8 = @splat(0);
        if (entry.has_stat) {
            std.mem.writeInt(u32, header[0..4], entry.ctime_sec, .big);
            std.mem.writeInt(u32, header[4..8], entry.ctime_nsec, .big);
            std.mem.writeInt(u32, header[8..12], entry.mtime_sec, .big);
            std.mem.writeInt(u32, header[12..16], entry.mtime_nsec, .big);
            std.mem.writeInt(u32, header[16..20], entry.dev, .big);
            std.mem.writeInt(u32, header[20..24], entry.ino, .big);
            std.mem.writeInt(u32, header[28..32], entry.uid, .big);
            std.mem.writeInt(u32, header[32..36], entry.gid, .big);
            std.mem.writeInt(u32, header[36..40], entry.file_size, .big);
        }

        std.mem.writeInt(u32, header[24..28], entry.mode, .big);
        @memcpy(header[40..60], &entry.oid);
        const length = std.math.cast(u16, @min(entry.path.len, 0xfff)) orelse return error.UnsafeTreePath;
        const extended = entry.extended_flags != 0;
        var flags: u16 = (@as(u16, entry.stage) << 12) | length;
        if (entry.assume_valid) flags |= assume_valid_flag;
        if (extended) flags |= extended_flag;
        std.mem.writeInt(u16, header[60..62], flags, .big);

        try writer.writeAll(&header);
        if (extended) {
            var extra: [2]u8 = undefined;
            std.mem.writeInt(u16, &extra, entry.extended_flags, .big);
            try writer.writeAll(&extra);
        }
        try writer.writeAll(entry.path);
        const entry_len = @as(usize, if (extended) 64 else 62) + entry.path.len + 1;
        const pad = (8 - (entry_len % 8)) % 8;
        try writer.writeAll(zeros[0 .. 1 + pad]);
    }
    const digest = writer.sha.finalResult();
    try writer.writeRaw(&digest);
    try writer.flush();
    try lock.sync(repo.io);
    var lock_buf: [4096]u8 = undefined;
    const lock_path = try repo.indexLockPath(&lock_buf);
    const idx_dir = repo.indexBaseDir();
    try idx_dir.rename(lock_path, idx_dir, repo.indexPath(), repo.io);
}

/// Replaces one file atomically; parent traversal never follows symlinks.
pub fn install(repo: Repo, entry: Entry, data: []const u8) !void {
    const p = try parent(repo, entry.path, true);
    defer p.dir.close(repo.io);
    var temp_buf: [512]u8 = undefined;
    const temporary = std.mem.print(&temp_buf, ".ugit-{s}.lock", .{p.name}) catch return error.UnsafeTreePath;
    var created_temp = false;
    var renamed = false;
    defer if (created_temp and !renamed) p.dir.deleteFile(repo.io, temporary) catch |err| std.log.err("remove worktree lock: {s}", .{@errorName(err)});
    if (entry.mode == 0o120000) {
        if (data.len == 0 or data.len > 4096 or std.mem.findScalar(u8, data, 0) != null) return error.InvalidSymlink;
        try p.dir.symLink(repo.io, data, temporary, .{});
        created_temp = true;
    } else {
        const file = try p.dir.createFile(repo.io, temporary, .{ .exclusive = true });
        created_temp = true;
        defer file.close(repo.io);
        try file.writeStreamingAll(repo.io, data);
        try file.setPermissions(repo.io, if (entry.mode == 0o100755) .fromMode(0o755) else .fromMode(0o644));
    }
    try p.dir.rename(temporary, p.dir, p.name, repo.io);
    renamed = true;
}

test "tree paths cannot target Git metadata or escape worktree" {
    for ([_][]const u8{
        "",
        ".",
        "..",
        ".git",
        ".git/config",
        "a/.GIT/hooks",
        "a/.Git",
        "../file",
        "a/./b",
        "a/../b",
        "a//b",
        "a/",
        "/absolute",
        "a\\b",
        "a\x00b",
    }) |path| try std.testing.expect(!validPath(path));
    for ([_][]const u8{
        "src/main.zig",
        ".gitignore",
        "a/.gitmodules",
        ".gita",
        "a/..b",
    }) |path| try std.testing.expect(validPath(path));
}

test "stat cache honors racy-git boundary and metadata match" {
    _ = &inspectEntry;
    const entry: Entry = .{
        .path = "a.txt",
        .oid = @splat(0),
        .mode = 0o100644,
        .mtime_sec = 100,
        .mtime_nsec = 500,
        .ino = 42,
        .file_size = 12,
        .has_stat = true,
    };
    const stat: std.Io.File.Stat = .{
        .inode = 42,
        .nlink = 1,
        .size = 12,
        .permissions = .fromMode(0o644),
        .kind = .file,
        .atime = null,
        .mtime = .{ .nanoseconds = 100 * std.time.ns_per_s + 500 },
        .ctime = .{ .nanoseconds = 100 * std.time.ns_per_s + 500 },
        .block_size = 4096,
    };
    // Strictly older than index mtime -> cache hit
    try std.testing.expect(statMatchesEntry(stat, entry, 0o100644, 100 * std.time.ns_per_s + 501));
    // Same timestamp as index (racy git) -> cache miss
    try std.testing.expect(!statMatchesEntry(stat, entry, 0o100644, 100 * std.time.ns_per_s + 500));
    // Mode mismatch -> cache miss
    try std.testing.expect(!statMatchesEntry(stat, entry, 0o100755, 101 * std.time.ns_per_s));
    // No index mtime -> cache miss
    try std.testing.expect(!statMatchesEntry(stat, entry, 0o100644, null));
}

test "parseRootCacheTree accepts valid root TREE and rejects invalidated entries" {
    const expected_oid: objects.Oid = .{
        0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef, 0x10, 0x20,
        0x30, 0x40, 0x50, 0x60, 0x70, 0x80, 0x90, 0xa0, 0xb0, 0xc0,
    };
    var valid_buf: [64]u8 = undefined;
    valid_buf[0] = 0;
    const header = try std.mem.print(valid_buf[1..], "42 3\n", .{});
    const oid_start = 1 + header.len;
    @memcpy(valid_buf[oid_start..][0..20], &expected_oid);
    const valid_data = valid_buf[0 .. oid_start + 20];

    if (parseRootCacheTree(valid_data, 42)) |parsed| {
        try std.testing.expectEqualSlices(u8, &expected_oid, &parsed);
    } else {
        return error.TestExpectedEqual;
    }
    // Entry count mismatch -> null
    try std.testing.expect(parseRootCacheTree(valid_data, 41) == null);
    // Truncated OID -> null
    try std.testing.expect(parseRootCacheTree(valid_data[0 .. valid_data.len - 1], 42) == null);
    // Invalidated cache-tree (-1) -> null
    try std.testing.expect(parseRootCacheTree("\x00-1 3\n", 42) == null);
    // Non-root path component -> null
    try std.testing.expect(parseRootCacheTree("sub\x0042 0\n01234567890123456789", 42) == null);
}

test "hasPathCollision catches non-adjacent file-directory collisions" {
    const zero: objects.Oid = @splat(0);
    const colliding = [_]Entry{
        .{ .path = "foo", .oid = zero, .mode = 0o100644 },
        .{ .path = "foo-bar", .oid = zero, .mode = 0o100644 },
        .{ .path = "foo/baz", .oid = zero, .mode = 0o100644 },
    };
    try std.testing.expect(hasPathCollision(&colliding));
    const clean = [_]Entry{
        .{ .path = "foo-bar", .oid = zero, .mode = 0o100644 },
        .{ .path = "foo/baz", .oid = zero, .mode = 0o100644 },
    };
    try std.testing.expect(!hasPathCollision(&clean));
}

pub fn fileMode(repo: Repo, path: []const u8) !?u32 {
    const p = parent(repo, path, false) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.SymLinkLoop => return null,
        else => return err,
    };
    defer p.dir.close(repo.io);
    const stat = p.dir.statFile(repo.io, p.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    return modeFromStat(stat);
}

pub const ReflinkResult = enum {
    cloned,
    unsupported,
    failed,
};

/// Attempts an O(1) copy-on-write reflink clone from `src` into `dst` using Linux `FICLONE`
/// (`_IOW(0x94, 9, int)` = `0x40049409`). Returns `.unsupported` when the OS or underlying
/// filesystem does not support reflinks so callers can fall back cleanly.
pub fn tryReflinkFile(src: std.Io.File, dst: std.Io.File) ReflinkResult {
    if (comptime @import("builtin").os.tag != .linux) return .unsupported;
    if (src.handle < 0 or dst.handle < 0) return .failed;
    const ficlone_ioctl: u32 = 0x4004_9409;
    const src_arg: usize = @intCast(src.handle);
    const rc = std.os.linux.ioctl(dst.handle, ficlone_ioctl, src_arg);
    const err = std.os.linux.errno(rc);
    if (err == .SUCCESS) return .cloned;
    if (err == .OPNOTSUPP or err == .XDEV or err == .NOSYS or err == .NOTTY or err == .INVAL or err == .TXTBSY) {
        return .unsupported;
    }
    return .failed;
}

/// Copies a regular file from `src_dir/src_name` to `dst_dir/dst_name` (never following symlinks),
/// always attempting a copy-on-write reflink first and falling back to bounded streaming I/O when
/// the OS or filesystem does not support reflinks.
pub fn copyFileReflink(
    io: std.Io,
    src_dir: std.Io.Dir,
    src_name: []const u8,
    dst_dir: std.Io.Dir,
    dst_name: []const u8,
    mode: ?std.Io.File.Permissions,
) !void {
    const src_file = try src_dir.openFile(io, src_name, .{ .follow_symlinks = false });
    defer src_file.close(io);
    const src_stat = try src_file.stat(io);
    if (src_stat.kind != .file) return error.InvalidObject;
    const max_copy_bytes: usize = 256 * 1024 * 1024;
    if (src_stat.size > max_copy_bytes) return error.ObjectTooLarge;

    var created_dst = false;
    var keep_dst = false;
    defer if (created_dst and !keep_dst) dst_dir.deleteFile(io, dst_name) catch |err| std.log.err("remove copy target: {s}", .{@errorName(err)});

    const dst_file = try dst_dir.createFile(io, dst_name, .{ .exclusive = true });
    created_dst = true;
    defer dst_file.close(io);
    const reflink = tryReflinkFile(src_file, dst_file);
    if (reflink != .cloned) {
        var buf: [65536]u8 = undefined;
        var total: u64 = 0;
        const max_chunks: usize = (max_copy_bytes / buf.len) + 2;
        var chunks: usize = 0;
        while (chunks < max_chunks) : (chunks += 1) {
            const n = src_file.readStreaming(io, &.{&buf}) catch |err| switch (err) {
                error.EndOfStream => break,
                else => return err,
            };
            if (n == 0) continue;
            total = try std.math.add(u64, total, n);
            if (total > max_copy_bytes) return error.ObjectTooLarge;
            try dst_file.writeStreamingAll(io, buf[0..n]);
        }
    }
    try dst_file.setPermissions(io, mode orelse src_stat.permissions);
    keep_dst = true;
}

/// Atomically installs a regular file entry into `dir/name` by reflinking from `src_file`.
/// Leaves `dir/name` untouched and cleans up its temporary lock file if reflink is unavailable.
pub fn installFromReflink(
    repo: Repo,
    dir: std.Io.Dir,
    name: []const u8,
    entry: Entry,
    src_file: std.Io.File,
) !ReflinkResult {
    if (entry.mode != 0o100644 and entry.mode != 0o100755) return .unsupported;
    var temp_buf: [512]u8 = undefined;
    const temporary = std.mem.print(&temp_buf, ".ugit-{s}.lock", .{name}) catch return error.UnsafeTreePath;
    var created_temp = false;
    var renamed = false;
    defer if (created_temp and !renamed) dir.deleteFile(repo.io, temporary) catch |err| std.log.err("remove worktree lock: {s}", .{@errorName(err)});
    {
        const dst_file = try dir.createFile(repo.io, temporary, .{ .exclusive = true });
        created_temp = true;
        defer dst_file.close(repo.io);
        const res = tryReflinkFile(src_file, dst_file);
        if (res != .cloned) return res;
        try dst_file.setPermissions(repo.io, if (entry.mode == 0o100755) .fromMode(0o755) else .fromMode(0o644));
    }
    try dir.rename(temporary, dir, name, repo.io);
    renamed = true;
    return .cloned;
}

/// Opens `entry.path` inside `repo`'s worktree without following symlinks if and only if it is
/// a regular file whose on-disk stat cleanly matches the index entry's non-racy stat cache.
/// Caller closes the returned file handle.
pub fn openCleanSourceFile(
    repo: Repo,
    dir_cache: *DirCache,
    entry: Entry,
    index_mtime_ns: ?i96,
) ?std.Io.File {
    if (entry.mode != 0o100644 and entry.mode != 0o100755) return null;
    if (!entry.has_stat) return null;
    const p = dir_cache.resolveParent(entry.path) catch return null;
    const file = p.dir.openFile(repo.io, p.name, .{ .follow_symlinks = false }) catch return null;
    const st = file.stat(repo.io) catch {
        file.close(repo.io);
        return null;
    };
    if (st.kind != .file) {
        file.close(repo.io);
        return null;
    }
    const disk_mode = modeFromStat(st) orelse {
        file.close(repo.io);
        return null;
    };
    if (!statMatchesEntry(st, entry, disk_mode, index_mtime_ns)) {
        file.close(repo.io);
        return null;
    }
    return file;
}

test "copyFileReflink copies content and permissions and rejects symlinks" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var payload: [4096]u8 = @splat(0);
    for (&payload, 0..) |*b, idx| {
        b.* = @truncate(idx *% 31 +% 7);
    }
    {
        const src = try tmp.dir.createFile(io, "src.bin", .{ .exclusive = true });
        defer src.close(io);
        try src.writeStreamingAll(io, &payload);
        try src.setPermissions(io, .fromMode(0o755));
    }

    try copyFileReflink(io, tmp.dir, "src.bin", tmp.dir, "dst.bin", null);

    const copied = try tmp.dir.readFileAlloc(io, "dst.bin", std.testing.allocator, .limited(65536));
    defer std.testing.allocator.free(copied);
    try std.testing.expectEqualSlices(u8, &payload, copied);

    const dst_stat = try tmp.dir.statFile(io, "dst.bin", .{ .follow_symlinks = false });
    try std.testing.expect((dst_stat.permissions.toMode() & 0o111) != 0);

    try tmp.dir.symLink(io, "src.bin", "link.bin", .{});
    try std.testing.expectError(error.SymLinkLoop, copyFileReflink(io, tmp.dir, "link.bin", tmp.dir, "dst2.bin", null));
}
