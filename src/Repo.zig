// SPDX-License-Identifier: GPL-3.0-only
//! Repository access. Owned objects are released by the caller.
const std = @import("std");
const objects = @import("objects.zig");
const Repo = @This();
const pack = @import("pack.zig");
const commit_graph = @import("commit_graph.zig");
const zlib = @import("zlib.zig");

const config_file = @import("config.zig");

allocator: std.mem.Allocator,
io: std.Io,
dir: std.Io.Dir,
git: std.Io.Dir,
common: std.Io.Dir,
packs: *pack.Cache,
cg: ?*commit_graph.Chain = null,
/// Sorted commits whose parents this repository lacks; see `isShallow`.
shallow: []const objects.Oid = &.{},
index_file: ?[]const u8 = null,
is_bare: bool = false,
objects_dir: ?std.Io.Dir = null,
alt_objects: ?*AltObjects = null,

pub const max_file_bytes: usize = 64 * 1024 * 1024;
pub const max_gc_pack_write_bytes: usize = 129 * 1024 * 1024;
pub const max_refs: usize = 100000;
pub const max_alternates: usize = 8;
pub const max_discovery_depth: usize = 64;

/// Canonical SHA-1 of the empty Git tree (`4b825dc642cb6eb9a060e54bf8d69288fbee4904`).
pub const empty_tree_oid: objects.Oid = .{
    0x4b, 0x82, 0x5d, 0xc6, 0x42, 0xcb, 0x6e, 0xb9, 0xa0, 0x60,
    0xe5, 0x4b, 0xf8, 0xd6, 0x92, 0x88, 0xfb, 0xee, 0x49, 0x04,
};

pub const AltEntry = struct {
    dir: std.Io.Dir,
    packs: pack.Cache,
};

pub const AltObjects = struct {
    entries: [max_alternates]AltEntry = undefined,
    len: usize = 0,

    pub fn deinit(self: *AltObjects, allocator: std.mem.Allocator, io: std.Io) void {
        for (self.entries[0..self.len]) |*e| {
            e.packs.deinit(allocator, io);
            e.dir.close(io);
        }
        self.len = 0;
    }

    pub fn invalidate(self: *AltObjects, allocator: std.mem.Allocator, io: std.Io) void {
        for (self.entries[0..self.len]) |*e| {
            e.packs.invalidate(allocator, io);
        }
    }
};

pub const OpenOptions = struct {
    git_dir_env: ?[]const u8 = null,
    index_file_env: ?[]const u8 = null,
    object_dir_env: ?[]const u8 = null,
    alt_object_dirs_env: ?[]const u8 = null,
    ceiling_dirs_env: ?[]const u8 = null,
};

pub const Object = struct {
    kind: objects.Kind,
    data: []u8,
};
pub const Ref = struct { name: []const u8, oid: objects.Oid };

pub fn open(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !Repo {
    return openWithOptions(allocator, io, path, .{});
}

pub fn openWithEnv(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    git_dir_env: ?[]const u8,
    index_file_env: ?[]const u8,
) !Repo {
    return openWithOptions(allocator, io, path, .{
        .git_dir_env = git_dir_env,
        .index_file_env = index_file_env,
    });
}

fn matchesCeiling(cur: []const u8, ceiling_env: ?[]const u8) bool {
    const raw = ceiling_env orelse return false;
    var it = std.mem.splitScalar(u8, raw, ':');
    while (it.next()) |entry| {
        const trimmed = std.mem.trimEnd(u8, entry, "/");
        if (trimmed.len == 0) {
            if (entry.len > 0 and std.mem.eql(u8, cur, "/")) return true;
            continue;
        }
        if (std.mem.eql(u8, cur, trimmed)) return true;
    }
    return false;
}

fn openGitInDir(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) !?std.Io.Dir {
    const opened = dir.openDir(io, ".git", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return null,
        error.NotDir => blk: {
            const pointer = try dir.readFileAlloc(io, ".git", allocator, .limited(4096));
            defer allocator.free(pointer);
            if (!std.mem.startsWith(u8, pointer, "gitdir: ")) return error.InvalidGitDirectory;
            const target = std.mem.trimEnd(u8, pointer[8..], "\r\n");
            if (target.len == 0 or std.mem.findAny(u8, target, "\r\n\x00") != null) return error.InvalidGitDirectory;
            // misra-lint: allow deprecated_api std.fs.path.isAbsolute is current; this is not deprecated std.Io.Dir.path.
            const base = if (std.fs.path.isAbsolute(target)) std.Io.Dir.cwd() else dir;
            break :blk try base.openDir(io, target, .{ .iterate = true });
        },
        else => return err,
    };
    errdefer opened.close(io);
    if (!try hasGitHead(io, opened)) {
        opened.close(io);
        return null;
    }
    return opened;
}

fn hasGitHead(io: std.Io, git: std.Io.Dir) !bool {
    const head_stat = git.statFile(io, "HEAD", .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return false,
        else => return err,
    };
    return head_stat.kind == .file or head_stat.kind == .sym_link;
}

fn parseAlternateObjectDirs(
    allocator: std.mem.Allocator,
    io: std.Io,
    base_dir: std.Io.Dir,
    raw: []const u8,
) !?*AltObjects {
    const alts = try allocator.create(AltObjects);
    alts.* = .{};
    errdefer {
        alts.deinit(allocator, io);
        allocator.destroy(alts);
    }
    var i: usize = 0;
    var path_buf: [4096]u8 = @splat(0);
    while (i < raw.len and alts.len < max_alternates) {
        var out_len: usize = 0;
        if (raw[i] == '"') {
            i += 1;
            while (i < raw.len and raw[i] != '"') {
                if (raw[i] == '\\' and i + 1 < raw.len) {
                    i += 1;
                }
                if (out_len >= path_buf.len) return error.InvalidPath;
                path_buf[out_len] = raw[i];
                out_len += 1;
                i += 1;
            }
            if (i < raw.len and raw[i] == '"') i += 1;
            if (i < raw.len and raw[i] == ':') i += 1;
        } else {
            while (i < raw.len and raw[i] != ':') {
                if (out_len >= path_buf.len) return error.InvalidPath;
                path_buf[out_len] = raw[i];
                out_len += 1;
                i += 1;
            }
            if (i < raw.len and raw[i] == ':') i += 1;
        }
        const p = path_buf[0..out_len];
        if (p.len == 0) continue;
        // misra-lint: allow deprecated_api std.fs.path.isAbsolute is current; this is not deprecated std.Io.Dir.path.
        const open_base = if (std.fs.path.isAbsolute(p)) std.Io.Dir.cwd() else base_dir;
        const d = open_base.openDir(io, p, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => continue,
            else => return err,
        };
        var pcache: pack.Cache = .init;
        pcache.pack_subpath = "pack";
        alts.entries[alts.len] = .{ .dir = d, .packs = pcache };
        alts.len += 1;
    }
    if (alts.len == 0) {
        allocator.destroy(alts);
        return null;
    }
    return alts;
}

pub fn openWithOptions(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    opts: OpenOptions,
) !Repo {
    var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    errdefer dir.close(io);
    var is_bare = false;
    const git: std.Io.Dir = if (opts.git_dir_env) |gd| blk: {
        // misra-lint: allow deprecated_api std.fs.path.isAbsolute is current; this is not deprecated std.Io.Dir.path.
        const base = if (std.fs.path.isAbsolute(gd)) std.Io.Dir.cwd() else dir;
        const opened = base.openDir(io, gd, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return error.NotAGitRepository,
            else => return err,
        };
        errdefer opened.close(io);
        if (!try hasGitHead(io, opened)) return error.NotAGitRepository;
        break :blk opened;
    } else blk: {
        if (try openGitInDir(allocator, io, dir)) |found| {
            break :blk found;
        }
        // Walk up parent directories respecting GIT_CEILING_DIRECTORIES.
        var real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const real_len = try dir.realPath(io, &real_buf);
        var cur: []const u8 = real_buf[0..real_len];
        var found_dir: ?std.Io.Dir = null;
        var found_git: ?std.Io.Dir = null;
        var depth: usize = 0;
        while (depth < max_discovery_depth) : (depth += 1) {
            if (matchesCeiling(cur, opts.ceiling_dirs_env)) break;
            // misra-lint: allow deprecated_api std.fs.path.dirname is current; this is not deprecated std.Io.Dir.path.
            const parent_slice = std.fs.path.dirname(cur) orelse break;
            if (parent_slice.len == 0 or std.mem.eql(u8, parent_slice, cur)) break;
            if (matchesCeiling(parent_slice, opts.ceiling_dirs_env)) break;
            cur = parent_slice;
            const cand_dir = std.Io.Dir.cwd().openDir(io, cur, .{ .iterate = true }) catch break;
            const maybe_git = openGitInDir(allocator, io, cand_dir) catch |err| {
                cand_dir.close(io);
                return err;
            };
            if (maybe_git) |cand_git| {
                found_dir = cand_dir;
                found_git = cand_git;
                break;
            }
            cand_dir.close(io);
        }
        if (found_dir) |d| {
            if (found_git) |g| {
                dir.close(io);
                // misra-lint: allow use_after_close Assignment replaces the closed start dir with the discovered repo root.
                dir = d;
                break :blk g;
            }
            d.close(io);
        }
        return error.NotAGitRepository;
    };
    errdefer git.close(io);
    const common_pointer = git.readFileAlloc(io, "commondir", allocator, .limited(4096)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    defer if (common_pointer) |bytes| allocator.free(bytes);
    const common_path = if (common_pointer) |bytes| std.mem.trimEnd(u8, bytes, "\r\n") else ".";
    if (common_path.len == 0 or std.mem.findAny(u8, common_path, "\r\n\x00") != null) return error.InvalidGitDirectory;
    const common = try git.openDir(io, common_path, .{ .iterate = true });
    errdefer common.close(io);

    // Detect bare repository when GIT_DIR is explicitly supplied.
    if (opts.git_dir_env != null) {
        const cfg = common.readFileAlloc(io, "config", allocator, .limited(256 * 1024)) catch null;
        defer if (cfg) |b| allocator.free(b);
        if (cfg) |bytes| {
            if (config_file.value(bytes, "core", "bare")) |val| {
                if (std.ascii.eqlIgnoreCase(val, "true")) is_bare = true;
            }
        }
        if (!is_bare) {
            var d_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            var g_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const d_len = dir.realPath(io, &d_buf) catch 0;
            const g_len = git.realPath(io, &g_buf) catch 0;
            if (d_len > 0 and g_len > 0 and std.mem.eql(u8, d_buf[0..d_len], g_buf[0..g_len])) {
                is_bare = true;
            }
        }
    }

    var objects_dir: ?std.Io.Dir = null;
    if (opts.object_dir_env) |od| {
        // misra-lint: allow deprecated_api std.fs.path.isAbsolute is current; this is not deprecated std.Io.Dir.path.
        const base = if (std.fs.path.isAbsolute(od)) std.Io.Dir.cwd() else dir;
        objects_dir = try base.openDir(io, od, .{ .iterate = true });
    }
    errdefer if (objects_dir) |od| od.close(io);

    const alt_objects = if (opts.alt_object_dirs_env) |aod|
        try parseAlternateObjectDirs(allocator, io, dir, aod)
    else
        null;
    errdefer if (alt_objects) |alts| {
        alts.deinit(allocator, io);
        allocator.destroy(alts);
    };

    const shallow = try loadShallow(allocator, io, common);
    errdefer allocator.free(shallow);

    const packs = try allocator.create(pack.Cache);
    errdefer allocator.destroy(packs);
    packs.* = .init;
    if (objects_dir != null) packs.pack_subpath = "pack";
    // The commit-graph records the parents that a shallow repository lacks, so Git ignores it there too.
    const cg: ?*commit_graph.Chain = if (shallow.len == 0) blk: {
        const chain = try allocator.create(commit_graph.Chain);
        chain.* = .init;
        break :blk chain;
    } else null;
    return .{
        .allocator = allocator,
        .io = io,
        .dir = dir,
        .git = git,
        .common = common,
        .packs = packs,
        .cg = cg,
        .shallow = shallow,
        .index_file = opts.index_file_env,
        .is_bare = is_bare,
        .objects_dir = objects_dir,
        .alt_objects = alt_objects,
    };
}

/// Reads the sorted boundary commits of a shallow repository; empty for a full one. Caller frees the slice.
fn loadShallow(allocator: std.mem.Allocator, io: std.Io, common: std.Io.Dir) ![]objects.Oid {
    const bytes = common.readFileAlloc(io, "shallow", allocator, .limited(max_file_bytes)) catch |err| switch (err) {
        error.FileNotFound => return allocator.alloc(objects.Oid, 0),
        else => return err,
    };
    defer allocator.free(bytes);
    var list: std.ArrayList(objects.Oid) = .empty;
    errdefer list.deinit(allocator);
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) continue;
        if (list.items.len >= max_refs) return error.TooManyRefs;
        try list.append(allocator, try objects.parseOid(line));
    }
    std.mem.sort(objects.Oid, list.items, {}, struct {
        fn less(_: void, a: objects.Oid, b: objects.Oid) bool {
            return std.mem.order(u8, &a, &b) == .lt;
        }
    }.less);
    return list.toOwnedSlice(allocator);
}

/// True for a commit whose parents were left out by a shallow clone or fetch.
pub fn isShallow(self: Repo, oid: objects.Oid) bool {
    return std.sort.binarySearch(objects.Oid, self.shallow, oid, struct {
        fn order(key: objects.Oid, item: objects.Oid) std.math.Order {
            return std.mem.order(u8, &key, &item);
        }
    }.order) != null;
}

pub fn openIndex(self: Repo) !std.Io.File {
    if (self.index_file) |idx_path| {
        // misra-lint: allow deprecated_api std.fs.path.isAbsolute is current; this is not deprecated std.Io.Dir.path.
        const base = if (std.fs.path.isAbsolute(idx_path)) std.Io.Dir.cwd() else self.dir;
        return base.openFile(self.io, idx_path, .{});
    }
    return self.git.openFile(self.io, "index", .{});
}

pub fn indexBaseDir(self: Repo) std.Io.Dir {
    if (self.index_file) |idx_path| {
        // misra-lint: allow deprecated_api std.fs.path.isAbsolute is current; this is not deprecated std.Io.Dir.path.
        return if (std.fs.path.isAbsolute(idx_path)) std.Io.Dir.cwd() else self.dir;
    }
    return self.git;
}

pub fn indexPath(self: Repo) []const u8 {
    return self.index_file orelse "index";
}

pub fn indexLockPath(self: Repo, buf: *[4096]u8) ![]const u8 {
    if (self.index_file) |idx_path| {
        return std.mem.print(buf, "{s}.lock", .{idx_path}) catch return error.InvalidPath;
    }
    return "index.lock";
}

pub fn close(self: Repo) void {
    if (self.cg) |cg| {
        cg.deinit(self.allocator, self.io);
        self.allocator.destroy(cg);
    }
    self.allocator.free(self.shallow);
    self.packs.deinit(self.allocator, self.io);
    self.allocator.destroy(self.packs);
    if (self.alt_objects) |alts| {
        alts.deinit(self.allocator, self.io);
        self.allocator.destroy(alts);
    }
    if (self.objects_dir) |od| od.close(self.io);
    self.common.close(self.io);
    self.git.close(self.io);
    self.dir.close(self.io);
}

pub fn invalidatePacks(self: Repo) void {
    self.packs.invalidate(self.allocator, self.io);
    if (self.alt_objects) |alts| alts.invalidate(self.allocator, self.io);
    if (self.cg) |cg| cg.invalidate(self.allocator, self.io);
}

pub fn commitGraphLookup(self: Repo, oid: objects.Oid) !?commit_graph.CommitMeta {
    if (self.objects_dir != null) return null;
    const cg = self.cg orelse return null;
    return cg.lookup(self.allocator, self.io, self.common, oid);
}

pub fn verifyPacks(self: Repo) !void {
    return self.packs.verifyAll(self.allocator, self.io, self.primaryPackBase());
}

/// Caller frees the returned data.
pub fn read(self: Repo, path: []const u8) ![]u8 {
    return self.metadataDir(path).readFileAlloc(self.io, path, self.allocator, .limited(max_file_bytes));
}

const PreparedWrite = struct {
    dir: std.Io.Dir,
    name: []const u8,
    lock: []u8,
    file: std.Io.File,
    published: bool = false,

    fn deinit(self: *const PreparedWrite, repo: Repo) void {
        self.file.close(repo.io);
        if (!self.published) self.dir.deleteFile(repo.io, self.lock) catch |err| {
            std.log.err("remove lock: {s}", .{@errorName(err)});
        };
        repo.allocator.free(self.lock);
        self.dir.close(repo.io);
    }

    fn publish(self: *PreparedWrite, io: std.Io) !void {
        try self.dir.rename(self.lock, self.dir, self.name, io);
        self.published = true;
    }
};

fn prepareWrite(self: Repo, path: []const u8, data: []const u8, limit: usize) !PreparedWrite {
    if (data.len > limit or !validPath(path)) return error.InvalidPath;
    if (std.mem.startsWith(u8, path, "refs/") and !validRef(path)) return error.InvalidRef;
    const parent = try self.gitParent(path);
    errdefer parent.dir.close(self.io);
    const lock = try self.allocator.print("{s}.lock", .{parent.name});
    errdefer self.allocator.free(lock);
    const file = try parent.dir.createFile(self.io, lock, .{ .exclusive = true });
    errdefer {
        file.close(self.io);
        parent.dir.deleteFile(self.io, lock) catch |err| {
            std.log.err("remove lock: {s}", .{@errorName(err)});
        };
    }
    try file.writeStreamingAll(self.io, data);
    return .{ .dir = parent.dir, .name = parent.name, .lock = lock, .file = file };
}

pub fn write(self: Repo, path: []const u8, data: []const u8) !void {
    var pending = try self.prepareWrite(path, data, max_file_bytes);
    defer pending.deinit(self);
    try pending.file.sync(self.io);
    try pending.publish(self.io);
    if (std.mem.eql(u8, path, "packed-refs")) self.packs.invalidatePackedRefs(self.allocator);
}

/// Stages and syncs both files before publishing the pack and then its index.
pub fn writePackPair(
    self: Repo,
    pack_path: []const u8,
    pack_data: []const u8,
    index_path: []const u8,
    index_data: []const u8,
    parallel_io: ?std.Io,
) !void {
    var pack_write = try self.prepareWrite(pack_path, pack_data, max_gc_pack_write_bytes);
    defer pack_write.deinit(self);
    var index_write = try self.prepareWrite(index_path, index_data, max_file_bytes);
    defer index_write.deinit(self);
    try syncPackPair(self.io, parallel_io, pack_write.file, index_write.file);
    try pack_write.publish(self.io);
    try index_write.publish(self.io);
}

/// Syncs the staged pack and index before materializing either file.
pub fn publishStagedGcPack(self: Repo, staged: *std.Io.File.Atomic, pack_name: []const u8, index_path: []const u8, index_data: []const u8, parallel_io: std.Io) !void {
    var index_write = try self.prepareWrite(index_path, index_data, max_file_bytes);
    defer index_write.deinit(self);
    try syncPackPair(self.io, parallel_io, staged.file, index_write.file);
    const original_name = staged.dest_sub_path;
    defer staged.dest_sub_path = original_name;
    staged.dest_sub_path = pack_name;
    try staged.replace(self.io);
    try index_write.publish(self.io);
}

fn syncPackPair(io: std.Io, parallel_io: ?std.Io, pack_file: std.Io.File, index_file: std.Io.File) !void {
    if (parallel_io) |bg_io| {
        if (bg_io.concurrent(std.Io.File.sync, .{ index_file, bg_io })) |future| {
            var task = future;
            const pack_result = pack_file.sync(io);
            const index_result = task.await(bg_io);
            try pack_result;
            return index_result;
        } else |err| switch (err) {
            error.ConcurrencyUnavailable => {},
        }
    }
    try pack_file.sync(io);
    try index_file.sync(io);
}

fn validPathSlow(path: []const u8) bool {
    if (path.len == 0 or path.len > 4096 or path[0] == '/') return false;
    var seg_start: usize = 0;
    for (path, 0..) |b, i| {
        if (b == 0 or b == '\\') return false;
        if (b == '/') {
            const part = path[seg_start..i];
            if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
            seg_start = i + 1;
        }
    }
    const tail = path[seg_start..];
    return tail.len > 0 and !std.mem.eql(u8, tail, ".") and !std.mem.eql(u8, tail, "..");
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

/// Caller frees the returned reference name; detached HEAD returns null.
pub fn head(self: Repo) !?[]u8 {
    const data = try self.read("HEAD");
    defer self.allocator.free(data);
    if (!std.mem.startsWith(u8, data, "ref: ")) return null;
    const name = std.mem.trim(u8, data[5..], "\r\n");
    if (!validRef(name) or !std.mem.startsWith(u8, name, "refs/heads/")) return error.InvalidRef;
    return try self.allocator.dupe(u8, name);
}

/// Checks the named reference itself, including a symbolic reference with a missing target.
pub fn exactRefExists(self: Repo, name: []const u8) !bool {
    const is_head = std.mem.eql(u8, name, "HEAD");
    if (!is_head and !validRef(name)) return false;
    if (self.read(name)) |data| {
        defer self.allocator.free(data);
        if (std.mem.startsWith(u8, data, "ref: ")) {
            const target = std.mem.trim(u8, data[5..], "\r\n");
            if (!validRef(target)) return error.InvalidRef;
        } else {
            _ = try objects.parseOid(std.mem.trim(u8, data, "\r\n"));
        }
        return true;
    } else |err| switch (err) {
        error.FileNotFound, error.NotDir, error.IsDir => {},
        else => return err,
    }
    if (is_head) return false;
    if (try self.packs.packedRefs(self.allocator, self.io, self.common)) |data| {
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |line| {
            if (line.len == 0 or line[0] == '#' or line[0] == '^') continue;
            if (line.len < 42 or line[40] != ' ') return error.InvalidRef;
            if (std.mem.eql(u8, line[41..], name)) {
                _ = try objects.parseOid(line[0..40]);
                return true;
            }
        }
    }
    return false;
}

/// Resolves an exact ref name (`HEAD` or `refs/...`) without short-name expansion.
pub fn resolveExactRef(self: Repo, ref_name: []const u8) !objects.Oid {
    if (!std.mem.eql(u8, ref_name, "HEAD") and !(std.mem.startsWith(u8, ref_name, "refs/") and validRef(ref_name))) {
        return error.InvalidRef;
    }
    var path_buf: [4096]u8 = @splat(0);
    if (ref_name.len > path_buf.len) return error.InvalidRef;
    @memcpy(path_buf[0..ref_name.len], ref_name);
    var path: []const u8 = path_buf[0..ref_name.len];
    for (0..8) |_| {
        const data = self.read(path) catch |err| switch (err) {
            error.FileNotFound => break,
            else => return err,
        };
        defer self.allocator.free(data);
        if (std.mem.startsWith(u8, data, "ref: ")) {
            const target = std.mem.trim(u8, data[5..], "\r\n");
            if (!validPath(target) or target.len > path_buf.len) return error.InvalidRef;
            @memmove(path_buf[0..target.len], target);
            path = path_buf[0..target.len];
            continue;
        }
        return objects.parseOid(std.mem.trim(u8, data, "\r\n"));
    }
    if (try self.packs.packedRefs(self.allocator, self.io, self.common)) |data| {
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |line| {
            if (line.len == 0 or line[0] == '#' or line[0] == '^') continue;
            if (line.len < 42 or line[40] != ' ') return error.InvalidRef;
            if (std.mem.eql(u8, line[41..], path)) {
                return objects.parseOid(line[0..40]);
            }
        }
    }
    return error.UnknownRef;
}

pub fn resolve(self: Repo, input: []const u8) !objects.Oid {
    const name = if (std.mem.endsWith(u8, input, "^{commit}")) input[0 .. input.len - 9] else input;
    if (name.len == 40) {
        if (objects.parseOid(name)) |oid| return oid else |_| {}
    }
    const prefixes = [_][]const u8{ "", "refs/", "refs/tags/", "refs/heads/", "refs/remotes/" };
    var candidate_bufs: [prefixes.len][4096]u8 = undefined;
    var candidates: [prefixes.len]?[]const u8 = @splat(null);
    var any_candidate = false;
    for (prefixes, 0..) |prefix, idx| {
        var path = try std.mem.print(&candidate_bufs[idx], "{s}{s}", .{ prefix, name });
        if (!validPath(path)) continue;
        for (0..8) |_| {
            const data = self.read(path) catch |err| switch (err) {
                error.FileNotFound => break,
                else => return err,
            };
            defer self.allocator.free(data);
            if (std.mem.startsWith(u8, data, "ref: ")) {
                const target = std.mem.trim(u8, data[5..], "\r\n");
                if (!validPath(target) or target.len > candidate_bufs[idx].len) return error.InvalidRef;
                @memmove(candidate_bufs[idx][0..target.len], target);
                path = candidate_bufs[idx][0..target.len];
                continue;
            }
            return objects.parseOid(std.mem.trim(u8, data, "\r\n"));
        }
        candidates[idx] = path;
        any_candidate = true;
    }
    if (any_candidate) {
        if (try self.packs.packedRefs(self.allocator, self.io, self.common)) |data| {
            var best_rank: usize = prefixes.len;
            var best_oid: ?objects.Oid = null;
            var lines = std.mem.splitScalar(u8, data, '\n');
            while (lines.next()) |line| {
                if (line.len == 0 or line[0] == '#' or line[0] == '^') continue;
                if (line.len < 42 or line[40] != ' ') return error.InvalidRef;
                const ref_name = line[41..];
                if (!validPath(ref_name)) return error.InvalidRef;
                for (candidates, 0..) |maybe_path, rank| {
                    if (rank >= best_rank) break;
                    const candidate = maybe_path orelse continue;
                    if (std.mem.eql(u8, ref_name, candidate)) {
                        best_oid = try objects.parseOid(line[0..40]);
                        best_rank = rank;
                        break;
                    }
                }
                if (best_rank == 0) break;
            }
            if (best_oid) |oid| return oid;
        }
    }
    if (name.len >= 4 and name.len < 40) {
        var hexadecimal = true;
        for (name) |byte| if (!std.ascii.isHex(byte)) {
            hexadecimal = false;
            break;
        };
        if (hexadecimal) {
            var found: ?objects.Oid = null;
            const scanLoosePrefix = struct {
                fn run(io: std.Io, base: std.Io.Dir, sub: []const u8, prefix_hex: []const u8, out: *?objects.Oid) !void {
                    const maybe_dir = base.openDir(io, sub, .{ .iterate = true }) catch |err| switch (err) {
                        error.FileNotFound => return,
                        else => return err,
                    };
                    defer maybe_dir.close(io);
                    var iterator = maybe_dir.iterate();
                    var visits: usize = 0;
                    while (try iterator.next(io)) |entry| {
                        visits += 1;
                        if (visits > pack.max_pack_objects) return error.TooManyObjects;
                        if (entry.kind != .file or entry.name.len != 38) continue;
                        if (!std.ascii.eqlIgnoreCase(entry.name[0 .. prefix_hex.len - 2], prefix_hex[2..])) continue;
                        var hex: [40]u8 = undefined;
                        hex[0] = std.ascii.toLower(prefix_hex[0]);
                        hex[1] = std.ascii.toLower(prefix_hex[1]);
                        @memcpy(hex[2..], entry.name);
                        const oid = objects.parseOid(&hex) catch continue;
                        if (out.*) |existing| {
                            if (!std.mem.eql(u8, &existing, &oid)) return error.AmbiguousObject;
                        } else {
                            out.* = oid;
                        }
                    }
                }
            }.run;

            var dir_buf: [16]u8 = undefined;
            const primary_sub = if (self.objects_dir != null)
                try std.mem.print(&dir_buf, "{c}{c}", .{ std.ascii.toLower(name[0]), std.ascii.toLower(name[1]) })
            else
                try std.mem.print(&dir_buf, "objects/{c}{c}", .{ std.ascii.toLower(name[0]), std.ascii.toLower(name[1]) });
            try scanLoosePrefix(self.io, self.primaryPackBase(), primary_sub, name, &found);
            try self.packs.findPrefix(self.allocator, self.io, self.primaryPackBase(), name, &found);
            if (self.alt_objects) |alts| {
                var alt_buf: [4]u8 = undefined;
                const alt_sub = try std.mem.print(&alt_buf, "{c}{c}", .{ std.ascii.toLower(name[0]), std.ascii.toLower(name[1]) });
                for (alts.entries[0..alts.len]) |*e| {
                    try scanLoosePrefix(self.io, e.dir, alt_sub, name, &found);
                    try e.packs.findPrefix(self.allocator, self.io, e.dir, name, &found);
                }
            }
            if (found) |oid| return oid;
        }
    }
    return error.UnknownRef;
}

pub fn freeRefs(self: Repo, refs_data: []Ref) void {
    for (refs_data) |ref| self.allocator.free(ref.name);
    self.allocator.free(refs_data);
}

/// Caller releases the result with freeRefs.
pub fn refs(self: Repo) ![]Ref {
    return self.refsWithPrefix("");
}

fn refLess(_: void, a: Repo.Ref, b: Repo.Ref) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

fn freeRefSlice(allocator: std.mem.Allocator, items: []const Repo.Ref) void {
    for (items) |ref| allocator.free(ref.name);
}

fn refsWithPrefixSlow(self: Repo, prefix: []const u8, packed_data: []const u8) ![]Ref {
    var list: std.ArrayList(Ref) = .empty;
    errdefer {
        freeRefSlice(self.allocator, list.items);
        list.deinit(self.allocator);
    }
    var by_name: std.StringHashMapUnmanaged(usize) = .empty;
    defer by_name.deinit(self.allocator);
    var lines = std.mem.splitScalar(u8, packed_data, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#' or line[0] == '^') continue;
        if (line.len < 42 or line[40] != ' ') return error.InvalidRef;
        const ref_name = line[41..];
        if (prefix.len > 0 and !std.mem.startsWith(u8, ref_name, prefix)) continue;
        if (!validPath(ref_name)) return error.InvalidRef;
        const oid = try objects.parseOid(line[0..40]);
        if (by_name.get(ref_name)) |idx| {
            list.items[idx].oid = oid;
        } else {
            if (list.items.len >= max_refs) return error.TooManyRefs;
            try list.ensureUnusedCapacity(self.allocator, 1);
            try by_name.ensureUnusedCapacity(self.allocator, 1);
            const name = try self.allocator.dupe(u8, ref_name);
            list.appendAssumeCapacity(.{ .name = name, .oid = oid });
            by_name.putAssumeCapacity(name, list.items.len - 1);
        }
    }
    const walk_sub = if (std.mem.startsWith(u8, prefix, "refs/tags/"))
        "refs/tags"
    else if (std.mem.startsWith(u8, prefix, "refs/heads/"))
        "refs/heads"
    else
        "refs";
    const refs_dir = self.common.openDir(self.io, walk_sub, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return list.toOwnedSlice(self.allocator),
        else => return err,
    };
    defer refs_dir.close(self.io);
    var walker = try refs_dir.walk(self.allocator);
    defer finishWalk(&walker, self.io);
    var visits: usize = 0;
    var path_buf: [4096]u8 = undefined;
    while (try walker.next(self.io)) |entry| {
        visits += 1;
        if (visits > max_refs) return error.TooManyRefs;
        if (entry.kind != .file) continue;
        const path = try std.mem.print(&path_buf, "{s}/{s}", .{ walk_sub, entry.path });
        if (prefix.len > 0 and !std.mem.startsWith(u8, path, prefix)) continue;
        const bytes = try self.read(path);
        defer self.allocator.free(bytes);
        if (std.mem.startsWith(u8, bytes, "ref: ")) continue;
        const oid = try objects.parseOid(std.mem.trim(u8, bytes, "\r\n"));
        if (by_name.get(path)) |idx| {
            list.items[idx].oid = oid;
        } else {
            if (list.items.len >= max_refs) return error.TooManyRefs;
            try list.ensureUnusedCapacity(self.allocator, 1);
            try by_name.ensureUnusedCapacity(self.allocator, 1);
            const owned = try self.allocator.dupe(u8, path);
            list.appendAssumeCapacity(.{ .name = owned, .oid = oid });
            by_name.putAssumeCapacity(owned, list.items.len - 1);
        }
    }
    return list.toOwnedSlice(self.allocator);
}

/// Lists refs whose full name starts with `prefix` (or all refs when `prefix` is empty).
/// Caller releases the result with freeRefs.
pub fn refsWithPrefix(self: Repo, prefix: []const u8) ![]Ref {
    var loose: std.ArrayList(Ref) = .empty;
    var loose_moved: usize = 0;
    errdefer {
        freeRefSlice(self.allocator, loose.items[loose_moved..]);
        loose.deinit(self.allocator);
    }

    const walk_sub = if (std.mem.startsWith(u8, prefix, "refs/tags/"))
        "refs/tags"
    else if (std.mem.startsWith(u8, prefix, "refs/heads/"))
        "refs/heads"
    else
        "refs";
    if (self.common.openDir(self.io, walk_sub, .{ .iterate = true })) |refs_dir| {
        defer refs_dir.close(self.io);
        var walker = try refs_dir.walk(self.allocator);
        defer finishWalk(&walker, self.io);
        var visits: usize = 0;
        var path_buf: [4096]u8 = undefined;
        while (try walker.next(self.io)) |entry| {
            visits += 1;
            if (visits > max_refs) return error.TooManyRefs;
            if (entry.kind != .file) continue;
            const path = try std.mem.print(&path_buf, "{s}/{s}", .{ walk_sub, entry.path });
            if (prefix.len > 0 and !std.mem.startsWith(u8, path, prefix)) continue;
            const bytes = try self.read(path);
            defer self.allocator.free(bytes);
            if (std.mem.startsWith(u8, bytes, "ref: ")) continue;
            const oid = try objects.parseOid(std.mem.trim(u8, bytes, "\r\n"));
            if (loose.items.len >= max_refs) return error.TooManyRefs;
            try loose.ensureUnusedCapacity(self.allocator, 1);
            const owned = try self.allocator.dupe(u8, path);
            loose.appendAssumeCapacity(.{ .name = owned, .oid = oid });
        }
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    if (loose.items.len > 1) {
        std.mem.sort(Ref, loose.items, {}, refLess);
    }

    const packed_data = (try self.packs.packedRefs(self.allocator, self.io, self.common)) orelse {
        return loose.toOwnedSlice(self.allocator);
    };

    const est_packed: usize = @min(max_refs, packed_data.len / 64 + 16);
    var list = try std.ArrayList(Ref).initCapacity(self.allocator, @min(max_refs, loose.items.len + est_packed));
    errdefer {
        freeRefSlice(self.allocator, list.items);
        list.deinit(self.allocator);
    }

    var lines = std.mem.splitScalar(u8, packed_data, '\n');
    var prev_packed_name: ?[]const u8 = null;
    var unsorted = false;
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#' or line[0] == '^') continue;
        if (line.len < 42 or line[40] != ' ') return error.InvalidRef;
        const ref_name = line[41..];
        if (prev_packed_name) |prev| {
            if (std.mem.order(u8, prev, ref_name) != .lt) {
                unsorted = true;
                break;
            }
        }
        prev_packed_name = ref_name;
        if (prefix.len > 0 and !std.mem.startsWith(u8, ref_name, prefix)) continue;
        if (!validPath(ref_name)) return error.InvalidRef;
        const oid = try objects.parseOid(line[0..40]);

        while (loose_moved < loose.items.len and std.mem.order(u8, loose.items[loose_moved].name, ref_name) == .lt) {
            if (list.items.len >= max_refs) return error.TooManyRefs;
            try list.append(self.allocator, loose.items[loose_moved]);
            loose_moved += 1;
        }
        if (loose_moved < loose.items.len and std.mem.eql(u8, loose.items[loose_moved].name, ref_name)) {
            if (list.items.len >= max_refs) return error.TooManyRefs;
            try list.append(self.allocator, loose.items[loose_moved]);
            loose_moved += 1;
            continue;
        }
        if (list.items.len >= max_refs) return error.TooManyRefs;
        try list.ensureUnusedCapacity(self.allocator, 1);
        const name = try self.allocator.dupe(u8, ref_name);
        list.appendAssumeCapacity(.{ .name = name, .oid = oid });
    }

    if (unsorted) {
        freeRefSlice(self.allocator, list.items);
        list.deinit(self.allocator);
        freeRefSlice(self.allocator, loose.items[loose_moved..]);
        loose.deinit(self.allocator);
        return self.refsWithPrefixSlow(prefix, packed_data);
    }

    while (loose_moved < loose.items.len) {
        if (list.items.len >= max_refs) return error.TooManyRefs;
        try list.append(self.allocator, loose.items[loose_moved]);
        loose_moved += 1;
    }
    loose.deinit(self.allocator);
    return list.toOwnedSlice(self.allocator);
}

pub const RefDetail = struct {
    name: []u8,
    oid: objects.Oid,
    symref: ?[]u8 = null,
    peeled_oid: ?objects.Oid = null,
};

pub fn freeRefDetails(self: Repo, items: []RefDetail) void {
    for (items) |item| {
        self.allocator.free(item.name);
        if (item.symref) |s| self.allocator.free(s);
    }
    self.allocator.free(items);
}

fn matchesAnyRefPrefix(name: []const u8, prefixes: []const []const u8) bool {
    if (prefixes.len == 0) return true;
    for (prefixes) |prefix| {
        const trimmed = std.mem.trimEnd(u8, prefix, "/");
        if (trimmed.len == 0) return true;
        if (std.mem.startsWith(u8, name, trimmed) and (name.len == trimmed.len or name[trimmed.len] == '/')) {
            return true;
        }
    }
    return false;
}

/// Lists all refs including symbolic refs (such as `refs/remotes/origin/HEAD`).
/// Caller frees the returned slice with `freeRefDetails`.
pub fn refsWithSymrefs(self: Repo) ![]RefDetail {
    return self.refsWithSymrefsFiltered(&.{});
}

fn refDetailLess(_: void, a: Repo.RefDetail, b: Repo.RefDetail) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

fn freeRefDetailSlice(allocator: std.mem.Allocator, items: []const Repo.RefDetail) void {
    for (items) |item| {
        allocator.free(item.name);
        if (item.symref) |s| allocator.free(s);
    }
}

fn refsWithSymrefsSlow(self: Repo, prefixes: []const []const u8, packed_data: []const u8) ![]RefDetail {
    var list: std.ArrayList(RefDetail) = .empty;
    errdefer {
        freeRefDetailSlice(self.allocator, list.items);
        list.deinit(self.allocator);
    }
    var by_name: std.StringHashMapUnmanaged(usize) = .empty;
    defer by_name.deinit(self.allocator);
    var lines = std.mem.splitScalar(u8, packed_data, '\n');
    var last_packed_idx: ?usize = null;
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '^') {
            if (last_packed_idx) |idx| {
                if (line.len >= 41) {
                    list.items[idx].peeled_oid = objects.parseOid(line[1..41]) catch null;
                }
            }
            continue;
        }
        if (line.len < 42 or line[40] != ' ') return error.InvalidRef;
        const ref_name = line[41..];
        if (!matchesAnyRefPrefix(ref_name, prefixes)) {
            last_packed_idx = null;
            continue;
        }
        if (!validPath(ref_name)) return error.InvalidRef;
        const oid = try objects.parseOid(line[0..40]);
        if (by_name.get(ref_name)) |idx| {
            list.items[idx].oid = oid;
            list.items[idx].peeled_oid = null;
            last_packed_idx = idx;
        } else {
            if (list.items.len >= max_refs) return error.TooManyRefs;
            try list.ensureUnusedCapacity(self.allocator, 1);
            try by_name.ensureUnusedCapacity(self.allocator, 1);
            const name = try self.allocator.dupe(u8, ref_name);
            list.appendAssumeCapacity(.{ .name = name, .oid = oid, .symref = null, .peeled_oid = null });
            const new_idx = list.items.len - 1;
            by_name.putAssumeCapacity(name, new_idx);
            last_packed_idx = new_idx;
        }
    }
    const refs_dir = self.common.openDir(self.io, "refs", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return list.toOwnedSlice(self.allocator),
        else => return err,
    };
    defer refs_dir.close(self.io);
    var walker = try refs_dir.walk(self.allocator);
    defer finishWalk(&walker, self.io);
    var visits: usize = 0;
    var path_buf: [4096]u8 = undefined;
    while (try walker.next(self.io)) |entry| {
        visits += 1;
        if (visits > max_refs) return error.TooManyRefs;
        if (entry.kind != .file) continue;
        const path = try std.mem.print(&path_buf, "refs/{s}", .{entry.path});
        if (!matchesAnyRefPrefix(path, prefixes)) continue;
        const bytes = try self.read(path);
        defer self.allocator.free(bytes);
        if (std.mem.startsWith(u8, bytes, "ref: ")) {
            const target = std.mem.trim(u8, bytes[5..], " \t\r\n");
            if (!validPath(target)) continue;
            const resolved = self.resolveExactRef(target) catch continue;
            if (by_name.get(path)) |idx| {
                const new_symref = try self.allocator.dupe(u8, target);
                if (list.items[idx].symref) |old_s| self.allocator.free(old_s);
                list.items[idx].oid = resolved;
                list.items[idx].peeled_oid = null;
                list.items[idx].symref = new_symref;
            } else {
                if (list.items.len >= max_refs) return error.TooManyRefs;
                try list.ensureUnusedCapacity(self.allocator, 1);
                try by_name.ensureUnusedCapacity(self.allocator, 1);
                const owned = try self.allocator.dupe(u8, path);
                errdefer self.allocator.free(owned);
                const owned_target = try self.allocator.dupe(u8, target);
                list.appendAssumeCapacity(.{ .name = owned, .oid = resolved, .symref = owned_target, .peeled_oid = null });
                by_name.putAssumeCapacity(owned, list.items.len - 1);
            }
            continue;
        }
        const oid = try objects.parseOid(std.mem.trim(u8, bytes, "\r\n"));
        if (by_name.get(path)) |idx| {
            list.items[idx].oid = oid;
            list.items[idx].peeled_oid = null;
            if (list.items[idx].symref) |old_s| {
                self.allocator.free(old_s);
                list.items[idx].symref = null;
            }
        } else {
            if (list.items.len >= max_refs) return error.TooManyRefs;
            try list.ensureUnusedCapacity(self.allocator, 1);
            try by_name.ensureUnusedCapacity(self.allocator, 1);
            const owned = try self.allocator.dupe(u8, path);
            list.appendAssumeCapacity(.{ .name = owned, .oid = oid, .symref = null, .peeled_oid = null });
            by_name.putAssumeCapacity(owned, list.items.len - 1);
        }
    }
    return list.toOwnedSlice(self.allocator);
}

/// Lists refs matching `prefixes` (or all refs when `prefixes` is empty), including symbolic refs.
/// Caller frees the returned slice with `freeRefDetails`.
pub fn refsWithSymrefsFiltered(self: Repo, prefixes: []const []const u8) ![]RefDetail {
    var loose: std.ArrayList(RefDetail) = .empty;
    var loose_moved: usize = 0;
    errdefer {
        freeRefDetailSlice(self.allocator, loose.items[loose_moved..]);
        loose.deinit(self.allocator);
    }

    if (self.common.openDir(self.io, "refs", .{ .iterate = true })) |refs_dir| {
        defer refs_dir.close(self.io);
        var walker = try refs_dir.walk(self.allocator);
        defer finishWalk(&walker, self.io);
        var visits: usize = 0;
        var path_buf: [4096]u8 = undefined;
        while (try walker.next(self.io)) |entry| {
            visits += 1;
            if (visits > max_refs) return error.TooManyRefs;
            if (entry.kind != .file) continue;
            const path = try std.mem.print(&path_buf, "refs/{s}", .{entry.path});
            if (!matchesAnyRefPrefix(path, prefixes)) continue;
            const bytes = try self.read(path);
            defer self.allocator.free(bytes);
            if (std.mem.startsWith(u8, bytes, "ref: ")) {
                const target = std.mem.trim(u8, bytes[5..], " \t\r\n");
                if (!validPath(target)) continue;
                const resolved = self.resolveExactRef(target) catch continue;
                if (loose.items.len >= max_refs) return error.TooManyRefs;
                try loose.ensureUnusedCapacity(self.allocator, 1);
                const owned = try self.allocator.dupe(u8, path);
                errdefer self.allocator.free(owned);
                const owned_target = try self.allocator.dupe(u8, target);
                loose.appendAssumeCapacity(.{ .name = owned, .oid = resolved, .symref = owned_target, .peeled_oid = null });
                continue;
            }
            const oid = try objects.parseOid(std.mem.trim(u8, bytes, "\r\n"));
            if (loose.items.len >= max_refs) return error.TooManyRefs;
            try loose.ensureUnusedCapacity(self.allocator, 1);
            const owned = try self.allocator.dupe(u8, path);
            loose.appendAssumeCapacity(.{ .name = owned, .oid = oid, .symref = null, .peeled_oid = null });
        }
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    if (loose.items.len > 1) {
        std.mem.sort(RefDetail, loose.items, {}, refDetailLess);
    }

    const packed_data = (try self.packs.packedRefs(self.allocator, self.io, self.common)) orelse {
        return loose.toOwnedSlice(self.allocator);
    };

    const est_packed: usize = if (prefixes.len == 0)
        @min(max_refs, packed_data.len / 64 + 16)
    else
        @min(64, packed_data.len / 64 + 16);
    var list = try std.ArrayList(RefDetail).initCapacity(self.allocator, @min(max_refs, loose.items.len + est_packed));
    errdefer {
        freeRefDetailSlice(self.allocator, list.items);
        list.deinit(self.allocator);
    }

    var lines = std.mem.splitScalar(u8, packed_data, '\n');
    var last_packed_idx: ?usize = null;
    var prev_packed_name: ?[]const u8 = null;
    var unsorted = false;
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '^') {
            if (last_packed_idx) |idx| {
                if (line.len >= 41) {
                    list.items[idx].peeled_oid = objects.parseOid(line[1..41]) catch null;
                }
            }
            continue;
        }
        if (line.len < 42 or line[40] != ' ') return error.InvalidRef;
        const ref_name = line[41..];
        if (prev_packed_name) |prev| {
            if (std.mem.order(u8, prev, ref_name) != .lt) {
                unsorted = true;
                break;
            }
        }
        prev_packed_name = ref_name;
        if (!matchesAnyRefPrefix(ref_name, prefixes)) {
            last_packed_idx = null;
            continue;
        }
        if (!validPath(ref_name)) return error.InvalidRef;
        const oid = try objects.parseOid(line[0..40]);

        while (loose_moved < loose.items.len and std.mem.order(u8, loose.items[loose_moved].name, ref_name) == .lt) {
            if (list.items.len >= max_refs) return error.TooManyRefs;
            try list.append(self.allocator, loose.items[loose_moved]);
            loose_moved += 1;
        }
        if (loose_moved < loose.items.len and std.mem.eql(u8, loose.items[loose_moved].name, ref_name)) {
            if (list.items.len >= max_refs) return error.TooManyRefs;
            try list.append(self.allocator, loose.items[loose_moved]);
            loose_moved += 1;
            last_packed_idx = null;
            continue;
        }
        if (list.items.len >= max_refs) return error.TooManyRefs;
        try list.ensureUnusedCapacity(self.allocator, 1);
        const name = try self.allocator.dupe(u8, ref_name);
        list.appendAssumeCapacity(.{ .name = name, .oid = oid, .symref = null, .peeled_oid = null });
        last_packed_idx = list.items.len - 1;
    }

    if (unsorted) {
        freeRefDetailSlice(self.allocator, list.items);
        list.deinit(self.allocator);
        freeRefDetailSlice(self.allocator, loose.items[loose_moved..]);
        loose.deinit(self.allocator);
        return self.refsWithSymrefsSlow(prefixes, packed_data);
    }

    while (loose_moved < loose.items.len) {
        if (list.items.len >= max_refs) return error.TooManyRefs;
        try list.append(self.allocator, loose.items[loose_moved]);
        loose_moved += 1;
    }
    loose.deinit(self.allocator);
    return list.toOwnedSlice(self.allocator);
}

fn primaryPackBase(self: Repo) std.Io.Dir {
    return self.objects_dir orelse self.common;
}

fn loosePath(self: Repo, buf: *[64]u8, hex: *const [40]u8) ![]const u8 {
    if (self.objects_dir != null) {
        return std.mem.print(buf, "{s}/{s}", .{ hex[0..2], hex[2..] });
    }
    return std.mem.print(buf, "objects/{s}/{s}", .{ hex[0..2], hex[2..] });
}

pub fn hasObject(self: Repo, oid: objects.Oid) !bool {
    const pbase = self.primaryPackBase();
    if (try self.packs.has(self.allocator, self.io, pbase, oid)) return true;
    const hex = objects.formatOid(oid);
    var path_buf: [64]u8 = undefined;
    const path = try self.loosePath(&path_buf, &hex);
    if (pbase.statFile(self.io, path, .{})) |_| {
        return true;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }
    if (self.alt_objects) |alts| {
        var alt_path_buf: [64]u8 = undefined;
        const alt_path = try std.mem.print(&alt_path_buf, "{s}/{s}", .{ hex[0..2], hex[2..] });
        for (alts.entries[0..alts.len]) |*e| {
            if (try e.packs.has(self.allocator, self.io, e.dir, oid)) return true;
            if (e.dir.statFile(self.io, alt_path, .{})) |_| {
                return true;
            } else |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            }
        }
    }
    if (std.mem.eql(u8, &oid, &empty_tree_oid)) return true;
    return false;
}

/// Returns the Git object kind without inflating commits present in the commit-graph.
pub fn objectType(self: Repo, oid: objects.Oid) !objects.Kind {
    if (std.mem.eql(u8, &oid, &empty_tree_oid)) return .tree;
    if (try self.commitGraphLookup(oid) != null) return .commit;
    const obj = try self.object(oid);
    defer self.allocator.free(obj.data);
    return obj.kind;
}

/// Caller frees object.data. Loose objects are SHA-1 verified; packed objects
/// rely on zlib Adler-32 and pack/idx integrity (use `objectVerified` in `fsck`).
pub fn object(self: Repo, oid: objects.Oid) !Object {
    const pbase = self.primaryPackBase();
    if (try self.packs.find(self.allocator, self.io, pbase, oid)) |packed_object| {
        return .{ .kind = packed_object.kind, .data = packed_object.data };
    }
    const hex = objects.formatOid(oid);
    var path_buf: [64]u8 = undefined;
    const path = try self.loosePath(&path_buf, &hex);
    if (self.looseObjectFromDir(pbase, path, oid)) |obj| {
        return obj;
    } else |err| switch (err) {
        error.UnknownObject => {},
        else => return err,
    }
    if (self.alt_objects) |alts| {
        var alt_path_buf: [64]u8 = undefined;
        const alt_path = try std.mem.print(&alt_path_buf, "{s}/{s}", .{ hex[0..2], hex[2..] });
        for (alts.entries[0..alts.len]) |*e| {
            if (try e.packs.find(self.allocator, self.io, e.dir, oid)) |packed_object| {
                return .{ .kind = packed_object.kind, .data = packed_object.data };
            }
            if (self.looseObjectFromDir(e.dir, alt_path, oid)) |obj| {
                return obj;
            } else |err| switch (err) {
                error.UnknownObject => {},
                else => return err,
            }
        }
    }
    if (std.mem.eql(u8, &oid, &empty_tree_oid)) {
        const empty = try self.allocator.alloc(u8, 0);
        return .{ .kind = .tree, .data = empty };
    }
    return error.UnknownObject;
}

pub const PrefixObject = pack.Cache.PrefixObject;

/// Reads up to `dst.len` prefix bytes of a non-delta packed object into caller-supplied storage
/// with zero heap allocation. Returns null if unavailable as a prefix (caller falls back to `object`).
pub fn objectPrefix(self: Repo, oid: objects.Oid, dst: []u8) !?PrefixObject {
    const pbase = self.primaryPackBase();
    if (try self.packs.findObjectPrefix(self.allocator, self.io, pbase, oid, dst)) |found| {
        return found;
    }
    if (self.alt_objects) |alts| {
        for (alts.entries[0..alts.len]) |*e| {
            if (try e.packs.findObjectPrefix(self.allocator, self.io, e.dir, oid, dst)) |found| {
                return found;
            }
        }
    }
    return null;
}

/// Returns a caller-owned filter over the current primary pack indexes, when economical.
pub fn primaryPackFilter(self: Repo, small_batch: []const objects.Oid) !?pack.OidFilter {
    return self.packs.buildOidFilter(self.allocator, self.io, self.primaryPackBase(), small_batch);
}

/// Returns a verified object from the primary pack store, or null if absent.
/// Caller frees returned object data.
pub fn primaryPackedObjectVerified(self: Repo, oid: objects.Oid) !?Object {
    if (try self.packs.find(self.allocator, self.io, self.primaryPackBase(), oid)) |packed_object| {
        errdefer self.allocator.free(packed_object.data);
        if (!packed_object.verified) {
            const actual = try objects.hash(packed_object.kind, packed_object.data);
            if (!std.mem.eql(u8, &actual, &oid)) return error.InvalidObject;
            self.packs.markVerified(packed_object.pack_index, packed_object.offset, oid);
        }
        return .{ .kind = packed_object.kind, .data = packed_object.data };
    }
    return null;
}

/// Caller frees object.data. Always verifies the canonical SHA-1 object ID,
/// including for packed objects (used by `fsck`).
pub fn objectVerified(self: Repo, oid: objects.Oid) !Object {
    if (try self.primaryPackedObjectVerified(oid)) |obj| return obj;
    const pbase = self.primaryPackBase();
    const hex = objects.formatOid(oid);
    var path_buf: [64]u8 = undefined;
    const path = try self.loosePath(&path_buf, &hex);
    if (self.looseObjectFromDir(pbase, path, oid)) |obj| {
        return obj;
    } else |err| switch (err) {
        error.UnknownObject => {},
        else => return err,
    }
    if (self.alt_objects) |alts| {
        var alt_path_buf: [64]u8 = undefined;
        const alt_path = try std.mem.print(&alt_path_buf, "{s}/{s}", .{ hex[0..2], hex[2..] });
        for (alts.entries[0..alts.len]) |*e| {
            if (try e.packs.find(self.allocator, self.io, e.dir, oid)) |packed_object| {
                errdefer self.allocator.free(packed_object.data);
                if (!packed_object.verified) {
                    const actual = try objects.hash(packed_object.kind, packed_object.data);
                    if (!std.mem.eql(u8, &actual, &oid)) return error.InvalidObject;
                    e.packs.markVerified(packed_object.pack_index, packed_object.offset, oid);
                }
                return .{ .kind = packed_object.kind, .data = packed_object.data };
            }
            if (self.looseObjectFromDir(e.dir, alt_path, oid)) |obj| {
                return obj;
            } else |err| switch (err) {
                error.UnknownObject => {},
                else => return err,
            }
        }
    }
    if (std.mem.eql(u8, &oid, &empty_tree_oid)) {
        const empty = try self.allocator.alloc(u8, 0);
        return .{ .kind = .tree, .data = empty };
    }
    return error.UnknownObject;
}

fn looseObjectFromDir(self: Repo, base: std.Io.Dir, path: []const u8, oid: objects.Oid) !Object {
    const file = base.openFile(self.io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return error.UnknownObject,
        else => return err,
    };
    defer file.close(self.io);
    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(self.allocator);
    const obj = try self.readLooseObject(file, oid, &scratch, false);
    @memmove(scratch.items[0..obj.data.len], obj.data);
    scratch.items.len = obj.data.len;
    return .{ .kind = obj.kind, .data = try scratch.toOwnedSlice(self.allocator) };
}

/// Validates the object read from an open loose file. The returned data borrows scratch storage
/// until scratch is modified or freed. The caller owns the file and scratch storage.
/// If requested, a cold scratch buffer reserves the decoded size from the loose header.
pub fn readLooseObject(self: Repo, file: std.Io.File, oid: objects.Oid, scratch: *std.ArrayList(u8), reserve_first: bool) !Object {
    if (reserve_first) {
        var gc_read_buf: [128 * 1024]u8 = undefined;
        return self.readLooseObjectBuffered(file, oid, scratch, true, &gc_read_buf, objects.max_object_bytes + 65);
    }
    var read_buf: [4096]u8 = undefined;
    return self.readLooseObjectBuffered(file, oid, scratch, false, &read_buf, objects.max_object_bytes + 65);
}

/// Reads a bounded loose object into caller-owned scratch for GC prefetch.
pub fn readSmallLooseObject(self: Repo, file: std.Io.File, oid: objects.Oid, scratch: *std.ArrayList(u8)) !Object {
    var read_buf: [64 * 1024]u8 = undefined;
    const max_prefetch_bytes = 256 * 1024 + 65;
    var file_reader = file.reader(self.io, &read_buf);
    const reader = &file_reader.interface;
    if (try peekFirstStoredBlock(reader)) |block| {
        if (block.final and block.payload.len == block.size and block.has_trailer) {
            const obj = try verifyLooseBytes(block.payload, oid);
            scratch.clearRetainingCapacity();
            try scratch.appendSlice(self.allocator, block.payload[obj.data_offset..]);
            return .{ .kind = obj.kind, .data = scratch.items };
        }
        // Stored blocks have no Huffman tables to reuse. Stream multiple
        // blocks directly into scratch instead of decoding the header twice.
        return self.readLooseObjectFromReader(reader, oid, scratch, false, max_prefetch_bytes);
    }
    if (try self.inflateBufferedLoose(reader, scratch, max_prefetch_bytes)) {
        const obj = try verifyLooseBytes(scratch.items, oid);
        return .{ .kind = obj.kind, .data = scratch.items[obj.data_offset..] };
    }
    return self.readLooseObjectFromReader(reader, oid, scratch, false, max_prefetch_bytes);
}

fn inflateBufferedLoose(self: Repo, reader: *std.Io.Reader, scratch: *std.ArrayList(u8), limit: usize) !bool {
    const bytes = reader.buffer[reader.seek..reader.end];
    if (bytes.len == 0 or bytes.len == reader.buffer.len) return false;
    // Small dynamic streams spend a substantial fraction of decode time
    // constructing Huffman tables. Reuse each slot's buffer to decode once.
    const small_stream_limit = 8192;
    const small_output_limit = 64 * 1024;
    if (bytes.len >= 3 and bytes.len <= small_stream_limit and (bytes[2] & 6) == 4 and limit > small_output_limit) {
        try scratch.ensureTotalCapacityPrecise(self.allocator, small_output_limit);
        const buffer = scratch.allocatedSlice()[0..small_output_limit];
        if (zlib.inflateBounded(bytes, buffer)) |written| {
            scratch.items = buffer[0..written];
            return true;
        } else |err| switch (err) {
            error.OutputTooLarge => {},
            else => return false,
        }
    }
    var prefix: [64]u8 = undefined;
    const length = zlib.inflatePrefix(bytes, &prefix) catch return false;
    const zero = std.mem.findScalar(u8, prefix[0..length], 0) orelse return false;
    const size = parseLooseSize(prefix[0..zero]) catch return false;
    const total = size + zero + 1;
    if (total >= limit) return false;
    try scratch.resize(self.allocator, total);
    _ = zlib.inflateExact(bytes, scratch.items) catch return false;
    return true;
}

fn readLooseObjectBuffered(self: Repo, file: std.Io.File, oid: objects.Oid, scratch: *std.ArrayList(u8), reserve_first: bool, read_buf: []u8, limit: usize) !Object {
    var file_reader = file.reader(self.io, read_buf);
    const reader = &file_reader.interface;
    if (reserve_first) {
        const prefix = reader.peek(3) catch return self.readLooseObjectFromReader(reader, oid, scratch, reserve_first, limit);
        if ((prefix[2] & 6) != 0 and try self.inflateBufferedLoose(reader, scratch, 256 * 1024 + 65)) {
            const obj = try verifyLooseBytes(scratch.items, oid);
            return .{ .kind = obj.kind, .data = scratch.items[obj.data_offset..] };
        }
    }
    return self.readLooseObjectFromReader(reader, oid, scratch, reserve_first, limit);
}

fn readLooseObjectFromReader(self: Repo, reader: *std.Io.Reader, oid: objects.Oid, scratch: *std.ArrayList(u8), reserve_first: bool, limit: usize) !Object {
    var inflater = std.compress.flate.Decompress.init(reader, .zlib, &.{});
    scratch.clearRetainingCapacity();
    if (reserve_first and scratch.capacity == 0) {
        try inflateLooseWithReserve(&inflater.reader, self.allocator, scratch);
    } else {
        try inflater.reader.appendRemaining(self.allocator, scratch, .limited(limit));
    }
    const obj = try verifyLooseBytes(scratch.items, oid);
    return .{ .kind = obj.kind, .data = scratch.items[obj.data_offset..] };
}

const LooseHeader = struct {
    kind: objects.Kind,
    data_offset: usize,
};

fn verifyLooseBytes(bytes: []const u8, oid: objects.Oid) !LooseHeader {
    const zero = std.mem.findScalar(u8, bytes, 0) orelse return error.InvalidObject;
    const space = std.mem.findScalar(u8, bytes[0..zero], ' ') orelse return error.InvalidObject;
    const size = try std.fmt.parseInt(usize, bytes[space + 1 .. zero], 10);
    const data = bytes[zero + 1 ..];
    if (size != data.len or size > objects.max_object_bytes) return error.InvalidObject;
    const kind = std.meta.stringToEnum(objects.Kind, bytes[0..space]) orelse return error.InvalidObject;
    const actual = try objects.hash(kind, data);
    if (!std.mem.eql(u8, &actual, &oid)) return error.InvalidObject;
    return .{ .kind = kind, .data_offset = zero + 1 };
}

const StoredLooseBlock = struct {
    payload: []const u8,
    size: usize,
    final: bool,
    has_trailer: bool,
};

/// Returns the buffered prefix of a stored first block without consuming the reader.
fn peekFirstStoredBlock(reader: *std.Io.Reader) !?StoredLooseBlock {
    const header_bytes = 7;
    const bytes = reader.peekGreedy(header_bytes) catch |err| switch (err) {
        error.EndOfStream => return null,
        else => return err,
    };
    if ((bytes[0] & 15) != 8 or (bytes[0] >> 4) > 7 or (bytes[2] & 6) != 0) return null;
    const size = std.mem.readInt(u16, bytes[3..5], .little);
    if (size != ~std.mem.readInt(u16, bytes[5..7], .little)) return null;
    const data = bytes[header_bytes..];
    return .{
        .payload = data[0..@min(data.len, size)],
        .size = size,
        .final = (bytes[2] & 1) != 0,
        .has_trailer = data.len >= @as(usize, size) + 4,
    };
}

/// Reads the declared loose object size for scheduling. Callers still validate the full object.
pub fn looseSizeHint(self: Repo, file: std.Io.File) !?usize {
    var input: [4096]u8 = undefined;
    var file_reader = file.reader(self.io, &input);
    if (try peekFirstStoredBlock(&file_reader.interface)) |block| {
        if (std.mem.findScalar(u8, block.payload[0..@min(64, block.payload.len)], 0)) |zero| {
            return try parseLooseSize(block.payload[0..zero]);
        }
    }
    var inflater = std.compress.flate.Decompress.init(&file_reader.interface, .zlib, &.{});
    var prefix: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&prefix);
    try inflater.reader.streamExact(&writer, prefix.len);
    const zero = std.mem.findScalar(u8, &prefix, 0) orelse return null;
    return try parseLooseSize(prefix[0..zero]);
}

fn parseLooseSize(header: []const u8) !usize {
    const space = std.mem.findScalar(u8, header, ' ') orelse return error.InvalidObject;
    const size = try std.fmt.parseInt(usize, header[space + 1 ..], 10);
    if (size > objects.max_object_bytes) return error.InvalidObject;
    return size;
}

fn inflateLooseWithReserve(reader: *std.Io.Reader, allocator: std.mem.Allocator, scratch: *std.ArrayList(u8)) !void {
    const prefix_len = 64;
    var output = std.Io.Writer.Allocating.fromArrayList(allocator, scratch);
    defer scratch.* = output.toArrayList();
    reader.streamExact(&output.writer, prefix_len) catch |err| switch (err) {
        error.EndOfStream => return,
        error.WriteFailed => return error.OutOfMemory,
        else => return err,
    };

    var limit: usize = objects.max_object_bytes + 65;
    const prefix = output.written();
    if (std.mem.findScalar(u8, prefix, 0)) |zero| {
        const size = try parseLooseSize(prefix[0..zero]);
        limit = size + zero + 2;
        if (limit <= prefix.len) return error.InvalidObject;
        try output.ensureTotalCapacityPrecise(limit);
    }
    reader.streamExact(&output.writer, limit - prefix_len) catch |err| switch (err) {
        error.EndOfStream => return,
        error.WriteFailed => return error.OutOfMemory,
        else => return err,
    };
    return error.StreamTooLong;
}

test "repository paths reject traversal and ambiguous components" {
    for ([_][]const u8{ "../HEAD", "/HEAD", "refs//x", "refs/./x", "refs/../x", "refs\\x", "a\x00b" }) |path| try std.testing.expect(!validPath(path));
    try std.testing.expect(validPath("refs/heads/main"));
}

pub fn storeObject(self: Repo, kind: objects.Kind, data: []const u8) !objects.Oid {
    const oid = try objects.hash(kind, data);
    try self.storeObjectWithOid(kind, data, oid);
    return oid;
}

/// Stores `data` under pre-computed `oid` if not already present in loose or packed storage.
pub fn storeObjectWithOid(self: Repo, kind: objects.Kind, data: []const u8, oid: objects.Oid) !void {
    if (data.len > objects.max_object_bytes) return error.ObjectTooLarge;
    if (try self.hasObject(oid)) return;
    const hex = objects.formatOid(oid);
    var path_buffer: [64]u8 = undefined;
    const path = try std.mem.print(&path_buffer, "objects/{s}/{s}", .{ hex[0..2], hex[2..] });
    var header_buf: [64]u8 = undefined;
    const header = try std.mem.print(&header_buf, "{s} {d}\x00", .{ @tagName(kind), data.len });
    const parent = try self.gitParent(path);
    defer parent.dir.close(self.io);
    var lock_buf: [64]u8 = undefined;
    const lock = try std.mem.print(&lock_buf, "{s}.lock", .{parent.name});
    const file = try parent.dir.createFile(self.io, lock, .{ .exclusive = true });
    var renamed = false;
    defer {
        file.close(self.io);
        if (!renamed) parent.dir.deleteFile(self.io, lock) catch |err| std.log.err("remove lock: {s}", .{@errorName(err)});
    }
    var write_buf: [8192]u8 = undefined;
    var file_writer = file.writer(self.io, &write_buf);
    try file_writer.interface.writeAll(&.{ 0x78, 0x01 });
    var adler: u32 = 1;
    var data_offset: usize = 0;
    {
        const first_data = @min(data.len, 65535 - header.len);
        const block_len = header.len + first_data;
        const block_u16 = std.math.cast(u16, block_len) orelse return error.Overflow;
        try file_writer.interface.writeByte(if (first_data == data.len) 1 else 0);
        try file_writer.interface.writeInt(u16, block_u16, .little);
        try file_writer.interface.writeInt(u16, ~block_u16, .little);
        try file_writer.interface.writeAll(header);
        adler = zlib.adler32Update(adler, header);
        if (first_data > 0) {
            const slice = data[0..first_data];
            try file_writer.interface.writeAll(slice);
            adler = zlib.adler32Update(adler, slice);
            data_offset = first_data;
        }
    }
    while (data_offset < data.len) {
        const length = @min(data.len - data_offset, 65535);
        const block_u16 = std.math.cast(u16, length) orelse return error.Overflow;
        try file_writer.interface.writeByte(if (length == data.len - data_offset) 1 else 0);
        try file_writer.interface.writeInt(u16, block_u16, .little);
        try file_writer.interface.writeInt(u16, ~block_u16, .little);
        const slice = data[data_offset..][0..length];
        try file_writer.interface.writeAll(slice);
        adler = zlib.adler32Update(adler, slice);
        data_offset += length;
    }
    try file_writer.interface.writeInt(u32, adler, .big);
    try file_writer.interface.flush();
    try file.sync(self.io);
    try parent.dir.rename(lock, parent.dir, parent.name, self.io);
    renamed = true;
}

pub fn validRef(name: []const u8) bool {
    if (!validPath(name) or !std.mem.startsWith(u8, name, "refs/")) return false;
    if (std.mem.findAny(u8, name, " ~^:?*[\\") != null or std.mem.find(u8, name, "..") != null or std.mem.find(u8, name, "@{") != null) return false;
    for (name) |byte| if (byte < 32 or byte == 127) return false;
    var components = std.mem.splitScalar(u8, name, '/');
    while (components.next()) |component| {
        if (component[0] == '.' or component[component.len - 1] == '.' or std.mem.endsWith(u8, component, ".lock")) return false;
    }
    return true;
}

pub fn deleteRef(self: Repo, path: []const u8) !void {
    if (!validRef(path)) return error.InvalidRef;
    if (try self.packs.packedRefs(self.allocator, self.io, self.common)) |data| {
        var output: std.Io.Writer.Allocating = .init(self.allocator);
        defer output.deinit();
        var skip_peeled = false;
        var removed = false;
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            if (line[0] == '^' and skip_peeled) continue;
            skip_peeled = line.len > 41 and std.mem.eql(u8, line[41..], path);
            if (skip_peeled) {
                removed = true;
            } else {
                try output.writer.print("{s}\n", .{line});
            }
        }
        if (removed) try self.write("packed-refs", output.written());
    }
    self.common.deleteFile(self.io, path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

/// Caller frees the returned list. OIDs are deduplicated across stores and packed OIDs are in pack-offset order.
pub fn allOids(self: Repo) ![]objects.Oid {
    var seen: std.AutoHashMapUnmanaged(objects.Oid, void) = .empty;
    defer seen.deinit(self.allocator);
    var out: std.ArrayList(objects.Oid) = .empty;
    errdefer out.deinit(self.allocator);
    const dir = if (self.objects_dir) |od|
        try od.openDir(self.io, ".", .{ .iterate = true })
    else
        try self.common.openDir(self.io, "objects", .{ .iterate = true });
    defer dir.close(self.io);
    var walker = try dir.walk(self.allocator);
    defer finishWalk(&walker, self.io);
    var visits: usize = 0;
    while (try walker.next(self.io)) |entry| {
        visits += 1;
        if (visits > pack.max_pack_objects + 1024) return error.TooManyObjects;
        if (entry.kind != .file) continue;
        if (std.mem.startsWith(u8, entry.path, "pack/")) continue;
        if (entry.path.len == 41 and entry.path[2] == '/') {
            var hex: [40]u8 = undefined;
            @memcpy(hex[0..2], entry.path[0..2]);
            @memcpy(hex[2..], entry.path[3..]);
            const oid = objects.parseOid(&hex) catch continue;
            if (!seen.contains(oid)) {
                if (seen.count() >= pack.max_pack_objects) return error.TooManyObjects;
                try seen.ensureUnusedCapacity(self.allocator, 1);
                try out.ensureUnusedCapacity(self.allocator, 1);
                seen.putAssumeCapacity(oid, {});
                out.appendAssumeCapacity(oid);
            }
        }
    }
    try self.packs.collectOids(self.allocator, self.io, self.primaryPackBase(), &seen, &out);
    return out.toOwnedSlice(self.allocator);
}

fn gitParent(self: Repo, path: []const u8) !struct { dir: std.Io.Dir, name: []const u8 } {
    const use_obj_dir = self.objects_dir != null and std.mem.startsWith(u8, path, "objects/");
    const base_dir = if (use_obj_dir) (self.objects_dir orelse self.metadataDir(path)) else self.metadataDir(path);
    const rel_path = if (use_obj_dir) path["objects/".len..] else path;
    var dir = try base_dir.openDir(self.io, ".", .{});
    errdefer dir.close(self.io);
    var parts = std.mem.splitScalar(u8, rel_path, '/');
    var name = parts.next() orelse return error.InvalidPath;
    while (parts.next()) |next| {
        dir.createDir(self.io, name, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        const child = try dir.openDir(self.io, name, .{ .follow_symlinks = false });
        dir.close(self.io);
        // misra-lint: allow use_after_close Assignment replaces the closed parent with a newly opened child handle.
        dir = child;
        name = next;
    }
    return .{ .dir = dir, .name = name };
}

/// Closes walker-owned handles even when traversal ends on an error.
pub fn finishWalk(walker: *std.Io.Dir.Walker, io: std.Io) void {
    while (walker.inner.stack.items.len > 0) walker.leave(io);
    walker.deinit();
}

fn metadataDir(self: Repo, path: []const u8) std.Io.Dir {
    if (std.mem.eql(u8, path, "HEAD") or
        std.mem.eql(u8, path, "index") or
        std.mem.eql(u8, path, "logs/HEAD") or
        std.mem.eql(u8, path, "FETCH_HEAD") or
        std.mem.eql(u8, path, "MERGE_HEAD") or
        std.mem.eql(u8, path, "MERGE_MSG") or
        std.mem.eql(u8, path, "MERGE_MODE") or
        std.mem.eql(u8, path, "SQUASH_MSG") or
        std.mem.eql(u8, path, "CHERRY_PICK_HEAD")) return self.git;
    return self.common;
}

pub fn hasPromisorPacks(self: Repo) !bool {
    const dir = self.primaryPackBase().openDir(self.io, self.packs.pack_subpath, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer dir.close(self.io);
    var iterator = dir.iterate();
    var count: usize = 0;
    while (try iterator.next(self.io)) |entry| {
        count += 1;
        if (count > 1024) return error.TooManyPacks;
        if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".promisor")) return true;
    }
    return false;
}
