// SPDX-License-Identifier: GPL-3.0-only
//! Local staging, tree serialization, committing, and restore operations.
const std = @import("std");
const Repo = @import("Repo.zig");
const config = @import("config.zig");
const graph = @import("graph.zig");
const ignore = @import("ignore.zig");
const mutate = @import("mutate.zig");
const objects = @import("objects.zig");
const sparse = @import("sparse.zig");
const worktree = @import("worktree.zig");

const max_tree_depth: usize = 256;
const max_tag_peel_depth: usize = 16;

pub const CommitOptions = struct {
    message: []const u8,
    amend: bool = false,
    quiet: bool = false,
};

const TreeItem = struct {
    name: []const u8,
    mode: u32,
    oid: objects.Oid,
};

const TreeFrame = struct {
    name: []const u8,
    items: std.ArrayList(TreeItem) = .empty,
};

fn oidEqual(a: objects.Oid, b: objects.Oid) bool {
    return std.mem.eql(u8, &a, &b);
}

fn entryLess(_: void, a: worktree.Entry, b: worktree.Entry) bool {
    return std.mem.order(u8, a.path, b.path) == .lt;
}

fn ensureSorted(entries: []worktree.Entry) void {
    if (entries.len < 2) return;
    for (1..entries.len) |i| {
        if (std.mem.order(u8, entries[i - 1].path, entries[i].path) == .gt) {
            std.mem.sort(worktree.Entry, entries, {}, entryLess);
            return;
        }
    }
}

fn treeItemLess(_: void, a: TreeItem, b: TreeItem) bool {
    const min_len = @min(a.name.len, b.name.len);
    const ord = std.mem.order(u8, a.name[0..min_len], b.name[0..min_len]);
    if (ord != .eq) return ord == .lt;
    const a_next: u16 = if (a.name.len > min_len)
        a.name[min_len]
    else if (a.mode == 0o40000)
        '/'
    else
        0;
    const b_next: u16 = if (b.name.len > min_len)
        b.name[min_len]
    else if (b.mode == 0o40000)
        '/'
    else
        0;
    return a_next < b_next;
}

fn storeTreeFrame(repo: Repo, frame: *TreeFrame) !objects.Oid {
    std.mem.sort(TreeItem, frame.items.items, {}, treeItemLess);
    var out: std.Io.Writer.Allocating = .init(repo.allocator);
    defer out.deinit();
    var mode_buf: [16]u8 = undefined;
    for (frame.items.items, 0..) |item, i| {
        if (i > 0 and std.mem.eql(u8, frame.items.items[i - 1].name, item.name)) return error.InvalidTree;
        const mode_str = try std.mem.print(&mode_buf, "{o}", .{item.mode});
        const entry_bytes = try std.math.add(usize, mode_str.len + 2 + 20, item.name.len);
        const next_total = try std.math.add(usize, out.written().len, entry_bytes);
        if (next_total > objects.max_object_bytes) return error.ObjectTooLarge;
        try out.writer.writeAll(mode_str);
        try out.writer.writeByte(' ');
        try out.writer.writeAll(item.name);
        try out.writer.writeByte(0);
        try out.writer.writeAll(&item.oid);
    }
    return repo.storeObject(.tree, out.written());
}

/// Serializes the current `.git/index` into canonical Git tree objects iteratively
/// and returns the root tree OID. An empty index produces the canonical empty tree.
pub fn writeTree(repo: Repo) !objects.Oid {
    const idx = try worktree.indexBorrowed(repo);
    defer idx.deinit(repo.allocator);

    if (idx.entries.len == 0) {
        return repo.storeObject(.tree, "");
    }

    ensureSorted(idx.entries);
    for (idx.entries) |entry| {
        if (entry.stage != 0) return error.UnmergedEntries;
    }
    if (worktree.hasPathCollision(idx.entries)) return error.InvalidIndex;

    var frames: [max_tree_depth]TreeFrame = undefined;
    frames[0] = .{ .name = "", .items = .empty };
    var depth: usize = 1;
    defer {
        for (0..depth) |i| frames[i].items.deinit(repo.allocator);
    }

    var dir_parts: [max_tree_depth][]const u8 = @splat("");

    for (idx.entries) |entry| {
        if (entry.stage != 0) return error.UnmergedEntries;
        if (!worktree.validPath(entry.path)) return error.UnsafeTreePath;
        if (entry.mode != 0o100644 and entry.mode != 0o100755 and entry.mode != 0o120000 and entry.mode != 0o160000) {
            return error.UnsupportedTreeMode;
        }

        var dir_count: usize = 0;
        var file_name: []const u8 = entry.path;
        var parts = std.mem.splitScalar(u8, entry.path, '/');
        while (parts.next()) |part| {
            if (parts.peek() != null) {
                if (dir_count >= max_tree_depth - 1) return error.PathTooDeep;
                dir_parts[dir_count] = part;
                dir_count += 1;
            } else {
                file_name = part;
            }
        }

        var common: usize = 0;
        const max_common = @min(depth - 1, dir_count);
        while (common < max_common) : (common += 1) {
            if (!std.mem.eql(u8, frames[common + 1].name, dir_parts[common])) break;
        }

        while (depth - 1 > common) {
            const top_idx = depth - 1;
            const sub_oid = try storeTreeFrame(repo, &frames[top_idx]);
            const sub_name = frames[top_idx].name;
            frames[top_idx].items.deinit(repo.allocator);
            depth -= 1;
            if (frames[depth - 1].items.items.len >= worktree.max_entries) return error.TooManyFiles;
            try frames[depth - 1].items.append(repo.allocator, .{
                .name = sub_name,
                .mode = 0o40000,
                .oid = sub_oid,
            });
        }

        while (depth - 1 < dir_count) {
            if (depth >= max_tree_depth) return error.PathTooDeep;
            frames[depth] = .{
                .name = dir_parts[depth - 1],
                .items = .empty,
            };
            depth += 1;
        }

        if (frames[depth - 1].items.items.len >= worktree.max_entries) return error.TooManyFiles;
        try frames[depth - 1].items.append(repo.allocator, .{
            .name = file_name,
            .mode = entry.mode,
            .oid = entry.oid,
        });
    }

    while (depth > 1) {
        const top_idx = depth - 1;
        const sub_oid = try storeTreeFrame(repo, &frames[top_idx]);
        const sub_name = frames[top_idx].name;
        frames[top_idx].items.deinit(repo.allocator);
        depth -= 1;
        if (frames[depth - 1].items.items.len >= worktree.max_entries) return error.TooManyFiles;
        try frames[depth - 1].items.append(repo.allocator, .{
            .name = sub_name,
            .mode = 0o40000,
            .oid = sub_oid,
        });
    }

    return storeTreeFrame(repo, &frames[0]);
}

fn resolveTreeOid(repo: Repo, rev: []const u8) !objects.Oid {
    var oid = try graph.resolveRev(repo, rev);
    for (0..max_tag_peel_depth) |_| {
        const obj = try repo.object(oid);
        defer repo.allocator.free(obj.data);
        switch (obj.kind) {
            .tree => return oid,
            .commit => {
                var header: graph.CommitHeader = undefined;
                try graph.parseCommitHeader(obj.data, &header);
                return header.tree;
            },
            .tag => {
                if (!std.mem.startsWith(u8, obj.data, "object ") or obj.data.len < 48 or obj.data[47] != '\n') {
                    return error.InvalidTag;
                }
                oid = try objects.parseOid(obj.data[7..47]);
            },
            .blob => return error.InvalidTree,
        }
    }
    return error.InvalidTag;
}

/// Iteratively expands a tree object into sorted flat entries. Caller frees with `worktree.free`.
fn expandTree(repo: Repo, tree_oid: objects.Oid) ![]worktree.Entry {
    const Pending = struct { oid: objects.Oid, path: []const u8 };
    var pending: std.ArrayList(Pending) = .empty;
    defer {
        for (pending.items) |item| repo.allocator.free(item.path);
        pending.deinit(repo.allocator);
    }
    try pending.ensureUnusedCapacity(repo.allocator, 1);
    // misra-lint: allow try_before_release Ownership moves into pending without a fallible step; pending's defer frees every path.
    const root_path = try repo.allocator.dupe(u8, "");
    pending.appendAssumeCapacity(.{ .oid = tree_oid, .path = root_path });

    var result: std.ArrayList(worktree.Entry) = .empty;
    errdefer {
        for (result.items) |item| repo.allocator.free(item.path);
        result.deinit(repo.allocator);
    }

    var path_buf: [4096]u8 = undefined;
    var next: usize = 0;
    while (next < pending.items.len) : (next += 1) {
        const item = pending.items[next];
        const obj = try repo.object(item.oid);
        defer repo.allocator.free(obj.data);
        if (obj.kind != .tree) return error.InvalidTree;
        var position: usize = 0;
        while (position < obj.data.len) {
            const rest = obj.data[position..];
            const space = std.mem.findScalar(u8, rest, ' ') orelse return error.InvalidTree;
            const zero = std.mem.findScalar(u8, rest, 0) orelse return error.InvalidTree;
            if (zero <= space or rest.len - zero - 1 < 20) return error.InvalidTree;
            const mode = try std.fmt.parseInt(u32, rest[0..space], 8);
            const name = rest[space + 1 .. zero];
            if (std.mem.findScalar(u8, name, '/') != null or !worktree.validPath(name)) return error.UnsafeTreePath;
            const path = std.mem.print(&path_buf, "{s}{s}{s}", .{
                item.path,
                if (item.path.len == 0) "" else "/",
                name,
            }) catch return error.UnsafeTreePath;
            const oid: objects.Oid = rest[zero + 1 ..][0..20].*;
            if (mode == 0o40000) {
                if (pending.items.len >= worktree.max_entries) return error.TooManyFiles;
                const path_copy = try repo.allocator.dupe(u8, path);
                errdefer repo.allocator.free(path_copy);
                try pending.append(repo.allocator, .{ .oid = oid, .path = path_copy });
            } else if (mode == 0o100644 or mode == 0o100755 or mode == 0o120000) {
                if (result.items.len >= worktree.max_entries) return error.TooManyFiles;
                const path_copy = try repo.allocator.dupe(u8, path);
                errdefer repo.allocator.free(path_copy);
                try result.append(repo.allocator, .{ .path = path_copy, .oid = oid, .mode = mode });
            } else {
                return error.UnsupportedTreeMode;
            }
            position += zero + 21;
        }
    }

    std.mem.sort(worktree.Entry, result.items, {}, entryLess);
    if (worktree.hasPathCollision(result.items)) return error.InvalidTree;
    return result.toOwnedSlice(repo.allocator);
}

pub fn writeIndexLocked(repo: Repo, entries: []const worktree.Entry) !void {
    var lock_buf: [4096]u8 = undefined;
    const lock_path = try repo.indexLockPath(&lock_buf);
    const idx_dir = repo.indexBaseDir();
    const index_lock = try idx_dir.createFile(repo.io, lock_path, .{ .exclusive = true });
    defer index_lock.close(repo.io);
    var installed_index = false;
    defer if (!installed_index) idx_dir.deleteFile(repo.io, lock_path) catch |err| std.log.err("remove index lock: {s}", .{@errorName(err)});
    try worktree.writeIndex(repo, entries, index_lock);
    installed_index = true;
}

/// Replaces `.git/index` from `tree_rev` (tree, commit, or tag). When `update_worktree` is true,
/// also removes deleted files and installs added/modified blobs into the worktree.
pub fn readTree(repo: Repo, tree_rev: []const u8, update_worktree: bool, reset_worktree: bool) !void {
    const tree_oid = try resolveTreeOid(repo, tree_rev);
    const target = try expandTree(repo, tree_oid);
    defer worktree.free(repo, target);

    if (!update_worktree) {
        _ = try sparse.carryOver(repo, target, &.{});
        try writeIndexLocked(repo, target);
        return;
    }

    var lock_buf: [4096]u8 = undefined;
    const lock_path = try repo.indexLockPath(&lock_buf);
    const idx_dir = repo.indexBaseDir();
    const index_lock = try idx_dir.createFile(repo.io, lock_path, .{ .exclusive = true });
    defer index_lock.close(repo.io);
    var installed_index = false;
    defer if (!installed_index) idx_dir.deleteFile(repo.io, lock_path) catch |err| std.log.err("remove index lock: {s}", .{@errorName(err)});

    try mutate.applyTree(repo, target, reset_worktree, index_lock);
    installed_index = true;
}

const IndexMap = std.StringHashMapUnmanaged(worktree.Entry);

fn deinitIndexMap(allocator: std.mem.Allocator, map: *IndexMap) void {
    var it = map.iterator();
    while (it.next()) |kv| allocator.free(kv.key_ptr.*);
    map.deinit(allocator);
}

fn loadIndexMap(repo: Repo, map: *IndexMap) !i96 {
    const idx = try worktree.indexWithMeta(repo);
    defer worktree.free(repo, idx.entries);

    const cap = std.math.cast(u32, idx.entries.len) orelse return error.TooManyFiles;
    try map.ensureTotalCapacity(repo.allocator, cap);
    for (idx.entries) |entry| {
        if (map.count() >= worktree.max_entries) return error.TooManyFiles;
        const path_copy = try repo.allocator.dupe(u8, entry.path);
        errdefer repo.allocator.free(path_copy);
        var copy = entry;
        copy.path = path_copy;
        const gop = try map.getOrPut(repo.allocator, path_copy);
        if (gop.found_existing) {
            repo.allocator.free(path_copy);
            copy.path = gop.key_ptr.*;
            gop.value_ptr.* = copy;
        } else {
            gop.value_ptr.* = copy;
        }
    }
    return idx.mtime_ns;
}

fn writeIndexMap(repo: Repo, map: *const IndexMap) !void {
    const count = map.count();
    const list = try repo.allocator.alloc(worktree.Entry, count);
    defer repo.allocator.free(list);
    var i: usize = 0;
    var it = map.iterator();
    while (it.next()) |kv| {
        list[i] = kv.value_ptr.*;
        i += 1;
    }
    std.mem.sort(worktree.Entry, list, {}, entryLess);
    try writeIndexLocked(repo, list);
}

fn splitTimestamp(ns: i96) struct { sec: u32, nsec: u32 } {
    if (ns <= 0) return .{ .sec = 0, .nsec = 0 };
    const u_ns = std.math.cast(u96, ns) orelse return .{ .sec = 0, .nsec = 0 };
    return .{
        .sec = @truncate(u_ns / std.time.ns_per_s),
        .nsec = @truncate(u_ns % std.time.ns_per_s),
    };
}

fn modeFromStat(stat: std.Io.File.Stat) ?u32 {
    return switch (stat.kind) {
        .sym_link => 0o120000,
        .file => if ((stat.permissions.toMode() & 0o111) != 0) @as(u32, 0o100755) else @as(u32, 0o100644),
        .block_device, .character_device, .directory, .named_pipe, .unix_domain_socket, .whiteout, .door, .event_port, .unknown => null,
    };
}

fn statMatchesEntry(stat: std.Io.File.Stat, entry: worktree.Entry, mode: u32, index_mtime_ns: i96) bool {
    if (!entry.has_stat) return false;
    if (entry.mode != mode) return false;
    if (stat.size != entry.file_size) return false;
    if (entry.ino != 0 and @as(u32, @truncate(stat.inode)) != entry.ino) return false;
    if (stat.mtime.nanoseconds < 0 or index_mtime_ns <= 0) return false;
    if (stat.mtime.nanoseconds >= index_mtime_ns) return false;

    const u_ns = std.math.cast(u96, stat.mtime.nanoseconds) orelse return false;
    const sec = u_ns / std.time.ns_per_s;
    const nsec = u_ns % std.time.ns_per_s;
    if (sec != entry.mtime_sec) return false;
    if (entry.mtime_nsec != 0) {
        return nsec == entry.mtime_nsec;
    }
    const u_idx_ns = std.math.cast(u96, index_mtime_ns) orelse return false;
    const idx_sec = u_idx_ns / std.time.ns_per_s;
    return sec < idx_sec;
}

fn putIndexEntry(repo: Repo, map: *IndexMap, path: []const u8, entry: worktree.Entry) !void {
    if (map.getPtr(path)) |existing| {
        var updated = entry;
        updated.path = existing.path;
        existing.* = updated;
        return;
    }
    if (map.count() >= worktree.max_entries) return error.TooManyFiles;
    const path_copy = try repo.allocator.dupe(u8, path);
    errdefer repo.allocator.free(path_copy);
    var inserted = entry;
    inserted.path = path_copy;
    try map.put(repo.allocator, path_copy, inserted);
}

fn stageFileInDir(
    repo: Repo,
    map: *IndexMap,
    dir: std.Io.Dir,
    basename: []const u8,
    rel_path: []const u8,
    stat: std.Io.File.Stat,
    index_mtime_ns: i96,
) !void {
    if (!worktree.validPath(rel_path)) return error.UnsafeTreePath;
    const mode = modeFromStat(stat) orelse return;

    if (stat.kind == .file) {
        if (map.get(rel_path)) |existing| {
            if (statMatchesEntry(stat, existing, mode, index_mtime_ns)) {
                return;
            }
        }
    }

    const oid: objects.Oid = blk: {
        if (stat.kind == .sym_link) {
            var link_buf: [4096]u8 = undefined;
            const len = try dir.readLink(repo.io, basename, &link_buf);
            const target_bytes = link_buf[0..len];
            const computed = try objects.hash(.blob, target_bytes);
            if (map.get(rel_path)) |existing| {
                if (oidEqual(existing.oid, computed) and existing.mode == mode and try repo.hasObject(computed)) {
                    break :blk computed;
                }
            }
            try repo.storeObjectWithOid(.blob, target_bytes, computed);
            break :blk computed;
        }
        if (stat.size > objects.max_object_bytes) return error.ObjectTooLarge;
        const data = try dir.readFileAlloc(repo.io, basename, repo.allocator, .limited(objects.max_object_bytes));
        defer repo.allocator.free(data);
        const computed = try objects.hash(.blob, data);
        if (map.get(rel_path)) |existing| {
            if (oidEqual(existing.oid, computed) and existing.mode == mode and try repo.hasObject(computed)) {
                break :blk computed;
            }
        }
        try repo.storeObjectWithOid(.blob, data, computed);
        break :blk computed;
    };

    const ctime = splitTimestamp(stat.ctime.nanoseconds);
    const mtime = splitTimestamp(stat.mtime.nanoseconds);
    const new_entry: worktree.Entry = .{
        .path = rel_path,
        .oid = oid,
        .mode = mode,
        .ctime_sec = ctime.sec,
        .ctime_nsec = ctime.nsec,
        .mtime_sec = mtime.sec,
        .mtime_nsec = mtime.nsec,
        .ino = @truncate(stat.inode),
        .file_size = @truncate(stat.size),
        .has_stat = true,
    };
    try putIndexEntry(repo, map, rel_path, new_entry);
}

fn pathMatchesPrefix(path: []const u8, prefix: []const u8) bool {
    if (prefix.len == 0) return true;
    if (std.mem.eql(u8, path, prefix)) return true;
    return path.len > prefix.len and std.mem.startsWith(u8, path, prefix) and path[prefix.len] == '/';
}

fn refreshTrackedEntries(repo: Repo, map: *IndexMap, prefix: []const u8, index_mtime_ns: i96) !void {
    var keys: std.ArrayList([]const u8) = .empty;
    defer keys.deinit(repo.allocator);

    var it = map.iterator();
    while (it.next()) |kv| {
        if (pathMatchesPrefix(kv.key_ptr.*, prefix) and !kv.value_ptr.ignoresWorktree()) {
            try keys.append(repo.allocator, kv.key_ptr.*);
        }
    }
    std.mem.sort([]const u8, keys.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.less);

    var dir_cache = worktree.DirCache.init(repo);
    defer dir_cache.deinit();

    for (keys.items) |path| {
        const p = dir_cache.resolveParent(path) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.SymLinkLoop => {
                if (map.fetchRemove(path)) |removed| repo.allocator.free(removed.key);
                continue;
            },
            else => return err,
        };
        const stat = p.dir.statFile(repo.io, p.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => {
                if (map.fetchRemove(path)) |removed| repo.allocator.free(removed.key);
                continue;
            },
            else => return err,
        };
        if (stat.kind == .directory) {
            if (map.getPtr(path)) |entry| {
                if (entry.mode == 0o160000) {
                    const oid = (try worktree.gitlinkHead(repo.allocator, repo.io, p.dir, p.name)) orelse entry.oid;
                    entry.oid = oid;
                    entry.has_stat = false;
                    continue;
                }
            }
        }
        if (modeFromStat(stat) == null) {
            if (map.fetchRemove(path)) |removed| repo.allocator.free(removed.key);
            continue;
        }
        try stageFileInDir(repo, map, p.dir, p.name, path, stat, index_mtime_ns);
    }
}

fn walkAndAddUntracked(
    repo: Repo,
    map: *IndexMap,
    matcher: *ignore.Matcher,
    start_dir: std.Io.Dir,
    prefix: []const u8,
    index_mtime_ns: i96,
) !void {
    var walker = try start_dir.walk(repo.allocator);
    defer Repo.finishWalk(&walker, repo.io);

    var path_buf: [4096]u8 = undefined;
    var visits: usize = 0;
    while (try walker.next(repo.io)) |entry| {
        visits += 1;
        if (visits > worktree.max_entries) return error.TooManyFiles;
        if (std.ascii.eqlIgnoreCase(entry.basename, ".git")) {
            if (entry.kind == .directory) walker.leave(repo.io);
            continue;
        }
        const rel_path = if (prefix.len == 0)
            entry.path
        else
            std.mem.print(&path_buf, "{s}/{s}", .{ prefix, entry.path }) catch return error.UnsafeTreePath;

        if (!worktree.validPath(rel_path)) {
            if (entry.kind == .directory) walker.leave(repo.io);
            continue;
        }
        if (entry.kind == .directory) {
            if (map.get(rel_path)) |tracked| {
                if (tracked.mode == 0o160000) {
                    walker.leave(repo.io);
                    continue;
                }
            }
        }
        if (try matcher.isIgnored(rel_path, entry.kind == .directory)) {
            if (entry.kind == .directory) walker.leave(repo.io);
            continue;
        }
        if (entry.kind == .directory) {
            const child = try entry.dir.openDir(repo.io, entry.basename, .{ .follow_symlinks = false });
            defer child.close(repo.io);
            if (child.statFile(repo.io, ".git", .{ .follow_symlinks = false })) |_| {
                walker.leave(repo.io);
                continue;
            } else |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            }
            continue;
        }
        if (entry.kind != .file and entry.kind != .sym_link) continue;
        if (map.contains(rel_path)) continue;
        const stat = try entry.dir.statFile(repo.io, entry.basename, .{ .follow_symlinks = false });
        try stageFileInDir(repo, map, entry.dir, entry.basename, rel_path, stat, index_mtime_ns);
    }
}

fn normalizePath(raw: []const u8) []const u8 {
    var path = raw;
    while (std.mem.startsWith(u8, path, "./")) {
        path = path[2..];
    }
    while (path.len > 0 and path[path.len - 1] == '/') {
        path = path[0 .. path.len - 1];
    }
    if (std.mem.eql(u8, path, ".")) return "";
    return path;
}

/// Stages working-tree changes into `.git/index`. When `all` is true (`add -A`), stages all
/// non-ignored files and removals across the worktree; otherwise stages the given `paths`.
pub fn add(repo: Repo, all: bool, paths: []const []const u8) !void {
    var map: IndexMap = .empty;
    defer deinitIndexMap(repo.allocator, &map);

    const index_mtime_ns = try loadIndexMap(repo, &map);

    var matcher = try ignore.Matcher.init(repo);
    defer matcher.deinit();

    if (all) {
        try refreshTrackedEntries(repo, &map, "", index_mtime_ns);
        try walkAndAddUntracked(repo, &map, &matcher, repo.dir, "", index_mtime_ns);
    } else {
        for (paths) |raw_path| {
            const norm = normalizePath(raw_path);
            if (norm.len == 0) {
                try refreshTrackedEntries(repo, &map, "", index_mtime_ns);
                try walkAndAddUntracked(repo, &map, &matcher, repo.dir, "", index_mtime_ns);
                continue;
            }
            if (!worktree.validPath(norm)) return error.UnsafeTreePath;

            for (norm, 0..) |byte, end| {
                if (byte != '/') continue;
                if (map.get(norm[0..end])) |entry| {
                    if (entry.mode == 0o160000) return error.UnsafeTreePath;
                }
            }

            const p_opt: ?worktree.Parent = worktree.parent(repo, norm, false) catch |err| switch (err) {
                error.FileNotFound, error.NotDir, error.SymLinkLoop => null,
                else => return err,
            };
            if (p_opt) |p| {
                defer p.dir.close(repo.io);
                const stat_opt: ?std.Io.File.Stat = p.dir.statFile(repo.io, p.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
                    error.FileNotFound => null,
                    else => return err,
                };
                if (stat_opt) |stat| {
                    if (stat.kind == .directory) {
                        try refreshTrackedEntries(repo, &map, norm, index_mtime_ns);
                        if (map.get(norm)) |entry| {
                            if (entry.mode == 0o160000) continue;
                        }
                        const sub = try p.dir.openDir(repo.io, p.name, .{ .follow_symlinks = false, .iterate = true });
                        defer sub.close(repo.io);
                        try walkAndAddUntracked(repo, &map, &matcher, sub, norm, index_mtime_ns);
                    } else if (stat.kind == .file or stat.kind == .sym_link) {
                        try stageFileInDir(repo, &map, p.dir, p.name, norm, stat, index_mtime_ns);
                    } else {
                        return error.UnsupportedFileType;
                    }
                    continue;
                }
            }

            // Path does not exist in worktree: remove matching tracked entries that belong there from index.
            var removed_any = false;
            var to_remove: std.ArrayList([]const u8) = .empty;
            defer to_remove.deinit(repo.allocator);
            var it = map.iterator();
            while (it.next()) |kv| {
                if (pathMatchesPrefix(kv.key_ptr.*, norm) and !kv.value_ptr.skipWorktree()) {
                    try to_remove.append(repo.allocator, kv.key_ptr.*);
                }
            }
            for (to_remove.items) |key| {
                if (map.fetchRemove(key)) |removed| {
                    repo.allocator.free(removed.key);
                    removed_any = true;
                }
            }
            if (!removed_any) return error.FileNotFound;
        }
    }

    try writeIndexMap(repo, &map);
}

fn firstLine(text: []const u8) []const u8 {
    const nl = std.mem.findScalar(u8, text, '\n') orelse return text;
    return std.mem.trimEnd(u8, text[0..nl], "\r");
}

fn appendHeadLog(
    repo: Repo,
    previous: objects.Oid,
    current: objects.Oid,
    user_name: []const u8,
    user_email: []const u8,
    timestamp: i64,
    prefix: []const u8,
    subject: []const u8,
) !void {
    const existing = repo.read("logs/HEAD") catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    defer if (existing) |bytes| repo.allocator.free(bytes);

    var output: std.Io.Writer.Allocating = .init(repo.allocator);
    defer output.deinit();
    if (existing) |bytes| try output.writer.writeAll(bytes);
    try output.writer.print("{s} {s} {s} <{s}> {d} +0000\t{s}{s}\n", .{
        objects.formatOid(previous),
        objects.formatOid(current),
        user_name,
        user_email,
        timestamp,
        prefix,
        subject,
    });
    if (output.written().len > Repo.max_file_bytes) return error.ReflogTooLarge;
    try repo.write("logs/HEAD", output.written());
}

/// Creates a commit object from the current `.git/index`, updates the active branch ref
/// (or detached `HEAD`), appends to `logs/HEAD`, and returns the new commit OID.
pub fn commit(repo: Repo, opts: CommitOptions) !objects.Oid {
    const tree_oid = try writeTree(repo);

    const head_ref = try repo.head();
    defer if (head_ref) |h| repo.allocator.free(h);

    const head_oid: ?objects.Oid = repo.resolve("HEAD") catch |err| switch (err) {
        error.UnknownRef => null,
        else => return err,
    };

    var parents: [graph.max_parents]objects.Oid = @splat(@splat(0));
    var parent_count: usize = 0;
    if (opts.amend) {
        const existing_head = head_oid orelse return error.UnbornHead;
        const head_obj = try repo.object(existing_head);
        defer repo.allocator.free(head_obj.data);
        if (head_obj.kind != .commit) return error.InvalidCommit;
        var header: graph.CommitHeader = undefined;
        try graph.parseHeaderOf(repo, existing_head, head_obj.data, &header);
        parent_count = header.parent_count;
        @memcpy(parents[0..parent_count], header.parents[0..parent_count]);
    } else if (head_oid) |oid| {
        parents[0] = oid;
        parent_count = 1;
        const merge_head_bytes: ?[]u8 = repo.git.readFileAlloc(repo.io, "MERGE_HEAD", repo.allocator, .limited(4096)) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        defer if (merge_head_bytes) |mh| repo.allocator.free(mh);
        if (merge_head_bytes) |mh| {
            var mh_lines = std.mem.splitScalar(u8, mh, '\n');
            while (mh_lines.next()) |raw_line| {
                const line = std.mem.trim(u8, raw_line, " \t\r");
                if (line.len == 0) continue;
                if (parent_count >= graph.max_parents) return error.TooManyParents;
                parents[parent_count] = try objects.parseOid(line);
                parent_count += 1;
            }
        }
    }

    const config_bytes = repo.read("config") catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    defer if (config_bytes) |bytes| repo.allocator.free(bytes);

    const user_name = if (config_bytes) |bytes|
        (config.value(bytes, "user", "name") orelse "ugit")
    else
        "ugit";
    const user_email = if (config_bytes) |bytes|
        (config.value(bytes, "user", "email") orelse "ugit@localhost")
    else
        "ugit@localhost";

    const timestamp = std.Io.Timestamp.now(repo.io, .real).toSeconds();
    const trimmed_msg = std.mem.trimEnd(u8, opts.message, "\n");

    var out: std.Io.Writer.Allocating = .init(repo.allocator);
    defer out.deinit();
    try out.writer.print("tree {s}\n", .{objects.formatOid(tree_oid)});
    for (parents[0..parent_count]) |parent_oid| {
        try out.writer.print("parent {s}\n", .{objects.formatOid(parent_oid)});
    }
    try out.writer.print("author {s} <{s}> {d} +0000\n", .{ user_name, user_email, timestamp });
    try out.writer.print("committer {s} <{s}> {d} +0000\n\n", .{ user_name, user_email, timestamp });
    try out.writer.writeAll(trimmed_msg);
    try out.writer.writeByte('\n');

    const commit_oid = try repo.storeObject(.commit, out.written());

    var oid_buf: [41]u8 = undefined;
    const oid_line = try std.mem.print(&oid_buf, "{s}\n", .{objects.formatOid(commit_oid)});
    try repo.write(head_ref orelse "HEAD", oid_line);

    if (!opts.amend and parent_count > 1) {
        for ([_][]const u8{ "MERGE_HEAD", "MERGE_MSG", "MERGE_MODE" }) |state_file| {
            repo.git.deleteFile(repo.io, state_file) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            };
        }
    }

    const prev_oid: objects.Oid = head_oid orelse @splat(0);
    const log_prefix: []const u8 = if (opts.amend)
        "commit (amend): "
    else if (head_oid == null)
        "commit (initial): "
    else if (parent_count > 1)
        "commit (merge): "
    else
        "commit: ";
    try appendHeadLog(repo, prev_oid, commit_oid, user_name, user_email, timestamp, log_prefix, firstLine(trimmed_msg));

    return commit_oid;
}

fn matchesAnyNormalized(entry_path: []const u8, paths: []const []const u8) bool {
    for (paths) |raw| {
        const norm = normalizePath(raw);
        if (pathMatchesPrefix(entry_path, norm)) return true;
    }
    return false;
}

/// Restores matching index entries from `HEAD` when `staged` is true, or restores matching
/// worktree files from `.git/index` when `staged` is false.
pub fn restore(repo: Repo, staged: bool, paths: []const []const u8) !void {
    if (paths.len == 0) return error.InvalidPath;
    for (paths) |raw| {
        const norm = normalizePath(raw);
        if (norm.len > 0 and !worktree.validPath(norm)) return error.UnsafeTreePath;
    }

    if (staged) {
        var map: IndexMap = .empty;
        defer deinitIndexMap(repo.allocator, &map);
        _ = try loadIndexMap(repo, &map);

        // Remove all matching entries currently in index.
        var to_remove: std.ArrayList([]const u8) = .empty;
        defer to_remove.deinit(repo.allocator);
        var it = map.iterator();
        while (it.next()) |kv| {
            if (matchesAnyNormalized(kv.key_ptr.*, paths)) {
                try to_remove.append(repo.allocator, kv.key_ptr.*);
            }
        }
        for (to_remove.items) |key| {
            if (map.fetchRemove(key)) |removed| repo.allocator.free(removed.key);
        }

        // Re-populate matching entries from HEAD tree (if HEAD is not unborn).
        const head_oid: ?objects.Oid = repo.resolve("HEAD") catch |err| switch (err) {
            error.UnknownRef => null,
            else => return err,
        };
        if (head_oid) |oid| {
            const head_entries = try worktree.tree(repo, oid);
            defer worktree.free(repo, head_entries);
            const old = try worktree.index(repo);
            defer worktree.free(repo, old);
            _ = try sparse.carryOver(repo, head_entries, old);
            for (head_entries) |entry| {
                if (matchesAnyNormalized(entry.path, paths)) {
                    try putIndexEntry(repo, &map, entry.path, entry);
                }
            }
        }

        try writeIndexMap(repo, &map);
        return;
    }

    const idx = try worktree.indexWithMeta(repo);
    defer worktree.free(repo, idx.entries);

    var matched_any = false;
    for (idx.entries) |entry| {
        if (entry.skipWorktree() or !matchesAnyNormalized(entry.path, paths)) continue;
        if (entry.stage != 0) return error.UnmergedEntries;
        matched_any = true;
        const obj = try repo.object(entry.oid);
        defer repo.allocator.free(obj.data);
        if (obj.kind != .blob) return error.InvalidTree;
        try worktree.install(repo, entry, obj.data);
    }
    if (!matched_any) return error.FileNotFound;
}

const TestRepo = struct {
    tmp: std.testing.TmpDir,
    repo: Repo,

    fn init() !TestRepo {
        const pack = @import("pack.zig");
        const allocator = std.testing.allocator;
        const io = std.testing.io;

        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDir(io, ".git", .default_dir);

        const dir = try tmp.dir.openDir(io, ".", .{ .iterate = true });
        errdefer dir.close(io);
        const git = try dir.openDir(io, ".git", .{ .iterate = true });
        errdefer git.close(io);
        const common = try git.openDir(io, ".", .{ .iterate = true });
        errdefer common.close(io);
        const packs = try allocator.create(pack.Cache);
        packs.* = .init;
        errdefer {
            packs.deinit(allocator, io);
            allocator.destroy(packs);
        }

        const repo: Repo = .{
            .allocator = allocator,
            .io = io,
            .dir = dir,
            .git = git,
            .common = common,
            .packs = packs,
        };
        try repo.write("HEAD", "ref: refs/heads/main\n");
        try repo.write("config", "[user]\n\tname = Test User\n\temail = test@example.invalid\n");
        return .{ .tmp = tmp, .repo = repo };
    }

    fn deinit(self: *TestRepo) void {
        self.repo.close();
        self.tmp.cleanup();
    }

    fn writeFile(self: *TestRepo, path: []const u8, contents: []const u8) !void {
        const p = try worktree.parent(self.repo, path, true);
        defer p.dir.close(self.repo.io);
        const file = try p.dir.createFile(self.repo.io, p.name, .{ .truncate = true });
        defer file.close(self.repo.io);
        try file.writeStreamingAll(self.repo.io, contents);
    }

    fn readFile(self: *TestRepo, path: []const u8) ![]u8 {
        const p = try worktree.parent(self.repo, path, false);
        defer p.dir.close(self.repo.io);
        return p.dir.readFileAlloc(self.repo.io, p.name, self.repo.allocator, .limited(1024 * 1024));
    }
};

test "writeTree empty index produces canonical empty tree OID" {
    var tr = try TestRepo.init();
    defer tr.deinit();

    const empty_oid = try writeTree(tr.repo);
    try std.testing.expectEqualStrings("4b825dc642cb6eb9a060e54bf8d69288fbee4904", &objects.formatOid(empty_oid));
}

test "writeTree builds nested directories with canonical Git sort order" {
    var tr = try TestRepo.init();
    defer tr.deinit();

    try tr.writeFile("foo-bar", "dash\n");
    try tr.writeFile("foo/a.txt", "nested-a\n");
    try tr.writeFile("foo/sub/b.txt", "nested-b\n");
    try tr.writeFile("foo0", "zero\n");

    try add(tr.repo, true, &.{});
    const root_tree = try writeTree(tr.repo);

    // Verify root tree entry order: "foo-bar" ('-'=45) < "foo/" ('/'=47) < "foo0" ('0'=48).
    const root_obj = try tr.repo.object(root_tree);
    defer tr.repo.allocator.free(root_obj.data);
    try std.testing.expectEqual(objects.Kind.tree, root_obj.kind);

    var names: [3][]const u8 = @splat("");
    var modes: [3]u32 = @splat(0);
    var count: usize = 0;
    var pos: usize = 0;
    while (pos < root_obj.data.len) {
        const rest = root_obj.data[pos..];
        const sp = std.mem.findScalar(u8, rest, ' ') orelse return error.InvalidTree;
        const nul = std.mem.findScalar(u8, rest, 0) orelse return error.InvalidTree;
        modes[count] = try std.fmt.parseInt(u32, rest[0..sp], 8);
        names[count] = rest[sp + 1 .. nul];
        count += 1;
        pos += nul + 21;
    }
    try std.testing.expectEqual(@as(usize, 3), count);
    try std.testing.expectEqualStrings("foo-bar", names[0]);
    try std.testing.expectEqual(@as(u32, 0o100644), modes[0]);
    try std.testing.expectEqualStrings("foo", names[1]);
    try std.testing.expectEqual(@as(u32, 0o40000), modes[1]);
    try std.testing.expectEqualStrings("foo0", names[2]);
    try std.testing.expectEqual(@as(u32, 0o100644), modes[2]);

    // Round-trip via expandTree.
    const expanded = try expandTree(tr.repo, root_tree);
    defer worktree.free(tr.repo, expanded);
    try std.testing.expectEqual(@as(usize, 4), expanded.len);
    try std.testing.expectEqualStrings("foo-bar", expanded[0].path);
    try std.testing.expectEqualStrings("foo/a.txt", expanded[1].path);
    try std.testing.expectEqualStrings("foo/sub/b.txt", expanded[2].path);
    try std.testing.expectEqualStrings("foo0", expanded[3].path);
}

test "add -A respects .gitignore and stages additions, modifications, and deletions" {
    var tr = try TestRepo.init();
    defer tr.deinit();

    try tr.writeFile(".gitignore", "*.tmp\nignored_dir/\n");
    try tr.writeFile("keep.txt", "v1\n");
    try tr.writeFile("skip.tmp", "ignored\n");
    try tr.writeFile("ignored_dir/secret.txt", "nope\n");
    try tr.writeFile("sub/file.txt", "sub1\n");

    try add(tr.repo, true, &.{});
    {
        const entries = try worktree.index(tr.repo);
        defer worktree.free(tr.repo, entries);
        try std.testing.expectEqual(@as(usize, 3), entries.len);
        try std.testing.expectEqualStrings(".gitignore", entries[0].path);
        try std.testing.expectEqualStrings("keep.txt", entries[1].path);
        try std.testing.expectEqualStrings("sub/file.txt", entries[2].path);
    }

    // Modify one file and delete another.
    try tr.writeFile("keep.txt", "v2\n");
    try tr.repo.dir.deleteFile(tr.repo.io, "sub/file.txt");

    try add(tr.repo, true, &.{});
    {
        const entries = try worktree.index(tr.repo);
        defer worktree.free(tr.repo, entries);
        try std.testing.expectEqual(@as(usize, 2), entries.len);
        try std.testing.expectEqualStrings(".gitignore", entries[0].path);
        try std.testing.expectEqualStrings("keep.txt", entries[1].path);
        const expected_v2 = try objects.hash(.blob, "v2\n");
        try std.testing.expectEqual(expected_v2, entries[1].oid);
    }
}

test "commit creates initial commit, follow-up commit, and amend preserving parents" {
    var tr = try TestRepo.init();
    defer tr.deinit();

    try tr.writeFile("a.txt", "first\n");
    try add(tr.repo, false, &.{"a.txt"});
    const c1 = try commit(tr.repo, .{ .message = "initial commit" });
    try std.testing.expectEqual(c1, try tr.repo.resolve("HEAD"));

    {
        const obj = try tr.repo.object(c1);
        defer tr.repo.allocator.free(obj.data);
        var hdr: graph.CommitHeader = undefined;
        try graph.parseCommitHeader(obj.data, &hdr);
        try std.testing.expectEqual(@as(usize, 0), hdr.parent_count);
        try std.testing.expect(std.mem.find(u8, obj.data, "author Test User <test@example.invalid> ") != null);
        try std.testing.expect(std.mem.endsWith(u8, obj.data, "\n\ninitial commit\n"));
    }

    try tr.writeFile("b.txt", "second\n");
    try add(tr.repo, false, &.{"b.txt"});
    const c2 = try commit(tr.repo, .{ .message = "second commit\n" });
    try std.testing.expectEqual(c2, try tr.repo.resolve("HEAD"));

    {
        const obj = try tr.repo.object(c2);
        defer tr.repo.allocator.free(obj.data);
        var hdr: graph.CommitHeader = undefined;
        try graph.parseCommitHeader(obj.data, &hdr);
        try std.testing.expectEqual(@as(usize, 1), hdr.parent_count);
        try std.testing.expectEqual(c1, hdr.parents[0]);
    }

    try tr.writeFile("b.txt", "second-amended\n");
    try add(tr.repo, false, &.{"b.txt"});
    const c2_amended = try commit(tr.repo, .{ .message = "second commit amended", .amend = true });
    try std.testing.expectEqual(c2_amended, try tr.repo.resolve("HEAD"));
    try std.testing.expect(!oidEqual(c2, c2_amended));

    {
        const obj = try tr.repo.object(c2_amended);
        defer tr.repo.allocator.free(obj.data);
        var hdr: graph.CommitHeader = undefined;
        try graph.parseCommitHeader(obj.data, &hdr);
        try std.testing.expectEqual(@as(usize, 1), hdr.parent_count);
        try std.testing.expectEqual(c1, hdr.parents[0]);
    }

    const reflog = try tr.repo.read("logs/HEAD");
    defer tr.repo.allocator.free(reflog);
    try std.testing.expect(std.mem.find(u8, reflog, "commit (initial): initial commit\n") != null);
    try std.testing.expect(std.mem.find(u8, reflog, "commit: second commit\n") != null);
    try std.testing.expect(std.mem.find(u8, reflog, "commit (amend): second commit amended\n") != null);
}

test "readTree restores index and worktree snapshot with -u --reset" {
    var tr = try TestRepo.init();
    defer tr.deinit();

    try tr.writeFile("keep.txt", "snap1\n");
    try tr.writeFile("nested/one.txt", "one\n");
    try add(tr.repo, true, &.{});
    const snap1 = try writeTree(tr.repo);

    // Mutate worktree and index.
    try tr.writeFile("keep.txt", "snap2\n");
    try tr.writeFile("extra/two.txt", "two\n");
    try tr.repo.dir.deleteFile(tr.repo.io, "nested/one.txt");
    try add(tr.repo, true, &.{});

    // Restore snapshot 1 via readTree(-u --reset).
    const snap1_hex = objects.formatOid(snap1);
    try readTree(tr.repo, &snap1_hex, true, true);

    const keep_bytes = try tr.readFile("keep.txt");
    defer tr.repo.allocator.free(keep_bytes);
    try std.testing.expectEqualStrings("snap1\n", keep_bytes);

    const one_bytes = try tr.readFile("nested/one.txt");
    defer tr.repo.allocator.free(one_bytes);
    try std.testing.expectEqualStrings("one\n", one_bytes);

    try std.testing.expectError(error.FileNotFound, tr.repo.dir.statFile(tr.repo.io, "extra/two.txt", .{}));

    const roundtrip_tree = try writeTree(tr.repo);
    try std.testing.expectEqual(snap1, roundtrip_tree);
}

test "restore --staged unstages index changes and restore resets worktree from index" {
    var tr = try TestRepo.init();
    defer tr.deinit();

    try tr.writeFile("a.txt", "base\n");
    try add(tr.repo, true, &.{});
    _ = try commit(tr.repo, .{ .message = "base" });
    const base_oid = try objects.hash(.blob, "base\n");

    // Stage a modification and a new file.
    try tr.writeFile("a.txt", "staged\n");
    try tr.writeFile("new.txt", "added\n");
    try add(tr.repo, true, &.{});

    // Unstage both via restore --staged.
    try restore(tr.repo, true, &.{"."});
    {
        const entries = try worktree.index(tr.repo);
        defer worktree.free(tr.repo, entries);
        try std.testing.expectEqual(@as(usize, 1), entries.len);
        try std.testing.expectEqualStrings("a.txt", entries[0].path);
        try std.testing.expectEqual(base_oid, entries[0].oid);
    }

    // Worktree still has "staged\n"; restore (without --staged) resets worktree from index.
    try restore(tr.repo, false, &.{"a.txt"});
    const a_bytes = try tr.readFile("a.txt");
    defer tr.repo.allocator.free(a_bytes);
    try std.testing.expectEqualStrings("base\n", a_bytes);
}

fn testFlags(repo: Repo, path: []const u8) !worktree.Entry {
    const entries = try worktree.index(repo);
    defer worktree.free(repo, entries);
    for (entries) |entry| {
        if (!std.mem.eql(u8, entry.path, path)) continue;
        var copy = entry;
        copy.path = path;
        return copy;
    }
    return error.FileNotFound;
}

test "sparse checkout keeps excluded paths out of the worktree and in the index" {
    var tr = try TestRepo.init();
    defer tr.deinit();
    const io = tr.repo.io;

    try tr.writeFile("docs/old.md", "old\n");
    try tr.writeFile("src/main.txt", "v1\n");
    try add(tr.repo, true, &.{});
    const first = try commit(tr.repo, .{ .message = "first" });
    try tr.writeFile("docs/new.md", "new\n");
    try tr.writeFile("src/main.txt", "v2\n");
    try add(tr.repo, true, &.{});
    const second = try commit(tr.repo, .{ .message = "second" });

    // As `git sparse-checkout set` leaves it: the setting is in config.worktree.
    try tr.repo.git.writeFile(io, .{ .sub_path = "config", .data = "[extensions]\n\tworktreeConfig = true\n" });
    try tr.repo.git.writeFile(io, .{ .sub_path = "config.worktree", .data = "[core]\n\tsparseCheckout = true\n" });
    try tr.repo.git.createDirPath(io, "info");
    try tr.repo.git.writeFile(io, .{ .sub_path = "info/sparse-checkout", .data = "/*\n!/docs/\n" });

    // A reset without `hard` moves clean files out.
    try mutate.reset(tr.repo, second, false, true);
    try std.testing.expectError(error.FileNotFound, tr.repo.dir.statFile(io, "docs", .{}));
    try std.testing.expect((try testFlags(tr.repo, "docs/old.md")).skipWorktree());
    try std.testing.expect((try testFlags(tr.repo, "docs/new.md")).skipWorktree());
    try std.testing.expect(!(try testFlags(tr.repo, "src/main.txt")).skipWorktree());

    // Staging does not take the missing files for deletions; restoring does not bring them back.
    try add(tr.repo, true, &.{});
    try mutate.restore(tr.repo);
    try restore(tr.repo, false, &.{"."});
    try restore(tr.repo, true, &.{"."});
    try std.testing.expect((try testFlags(tr.repo, "docs/new.md")).skipWorktree());
    try std.testing.expectError(error.FileNotFound, tr.repo.dir.statFile(io, "docs", .{}));

    // Paths that come back into the index later are excluded too.
    try mutate.reset(tr.repo, first, true, true);
    try std.testing.expectError(error.FileNotFound, testFlags(tr.repo, "docs/new.md"));
    try mutate.reset(tr.repo, second, true, true);
    try std.testing.expect((try testFlags(tr.repo, "docs/new.md")).skipWorktree());
    try std.testing.expectError(error.FileNotFound, tr.repo.dir.statFile(io, "docs", .{}));

    // A file that exists although it is excluded is compared again, and a local change blocks a reset.
    try tr.writeFile("docs/old.md", "edited\n");
    try std.testing.expect(!(try testFlags(tr.repo, "docs/old.md")).skipWorktree());
    try std.testing.expectError(error.WorktreeConflict, mutate.reset(tr.repo, second, false, true));
    try tr.repo.dir.deleteFile(io, "docs/old.md");

    // Patterns that include the directory again bring the files back.
    try tr.repo.git.writeFile(io, .{ .sub_path = "info/sparse-checkout", .data = "/*\n" });
    try mutate.reset(tr.repo, second, false, true);
    const back = try tr.readFile("docs/new.md");
    defer tr.repo.allocator.free(back);
    try std.testing.expectEqualStrings("new\n", back);
}

test "flags set by hand survive index rewrites and do not hide changes from a reset" {
    var tr = try TestRepo.init();
    defer tr.deinit();

    try tr.writeFile("local.cfg", "default\n");
    try tr.writeFile("main.txt", "v1\n");
    try add(tr.repo, true, &.{});
    const first = try commit(tr.repo, .{ .message = "first" });
    try tr.writeFile("local.cfg", "new default\n");
    try add(tr.repo, true, &.{});
    const second = try commit(tr.repo, .{ .message = "second" });

    {
        const entries = try worktree.index(tr.repo);
        defer worktree.free(tr.repo, entries);
        for (entries) |*entry| {
            entry.assume_valid = true;
            if (std.mem.eql(u8, entry.path, "local.cfg")) entry.setSkipWorktree(true);
        }
        try writeIndexLocked(tr.repo, entries);
    }
    try tr.writeFile("local.cfg", "mine\n");
    try add(tr.repo, true, &.{});
    const kept = try testFlags(tr.repo, "local.cfg");
    try std.testing.expect(kept.skipWorktree() and kept.assume_valid);
    try std.testing.expectEqual(try objects.hash(.blob, "new default\n"), kept.oid);

    // The same commit leaves the file alone; another version of the file must not overwrite it.
    try mutate.reset(tr.repo, second, true, true);
    try std.testing.expectError(error.WorktreeConflict, mutate.reset(tr.repo, first, false, true));
    const mine = try tr.readFile("local.cfg");
    defer tr.repo.allocator.free(mine);
    try std.testing.expectEqualStrings("mine\n", mine);
    try mutate.reset(tr.repo, first, true, true);
    const replaced = try tr.readFile("local.cfg");
    defer tr.repo.allocator.free(replaced);
    try std.testing.expectEqualStrings("default\n", replaced);
    const flags = try testFlags(tr.repo, "local.cfg");
    try std.testing.expect(flags.skipWorktree() and !flags.assume_valid);
}

test "unstaging keeps an edited file modified" {
    var tr = try TestRepo.init();
    defer tr.deinit();

    try tr.writeFile("a.txt", "base\n");
    try tr.writeFile("b.txt", "same\n");
    try add(tr.repo, true, &.{});
    const first = try commit(tr.repo, .{ .message = "first" });
    try tr.writeFile("a.txt", "edited\n");
    try add(tr.repo, true, &.{});
    // The recorded times would hide the edit in any index written later than this file.
    const first_hex = objects.formatOid(first);
    for ([_]bool{ true, false }) |unstage| {
        if (unstage) try restore(tr.repo, true, &.{"a.txt"}) else try readTree(tr.repo, &first_hex, false, false);
        try std.testing.expect(!(try testFlags(tr.repo, "a.txt")).has_stat);
        try std.testing.expectEqual(unstage, (try testFlags(tr.repo, "b.txt")).has_stat);
    }
    try mutate.reset(tr.repo, first, true, true);
    try std.testing.expect((try testFlags(tr.repo, "a.txt")).has_stat);
    try std.testing.expect((try testFlags(tr.repo, "b.txt")).has_stat);
}
