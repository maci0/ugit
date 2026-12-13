// SPDX-License-Identifier: GPL-3.0-only
//! Updater worktree transitions. Git metadata and worktree paths stay separate.
const std = @import("std");
const Repo = @import("Repo.zig");
const transport = @import("transport.zig");
const graph = @import("graph.zig");
const objects = @import("objects.zig");
const worktree = @import("worktree.zig");
const ignore = @import("ignore.zig");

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

fn comparePathToEntry(key: []const u8, entry: worktree.Entry) std.math.Order {
    return std.mem.order(u8, key, entry.path);
}

fn compareDirPrefixToEntry(dir_path: []const u8, entry: worktree.Entry) std.math.Order {
    const min_len = @min(dir_path.len, entry.path.len);
    const prefix_ord = std.mem.order(u8, dir_path[0..min_len], entry.path[0..min_len]);
    if (prefix_ord != .eq) return prefix_ord;
    if (entry.path.len <= dir_path.len) return .gt;
    const next_byte = entry.path[dir_path.len];
    if ('/' < next_byte) return .lt;
    if ('/' > next_byte) return .gt;
    return if (entry.path.len == dir_path.len + 1) .eq else .lt;
}

fn hasTrackedDescendant(entries: []const worktree.Entry, dir_path: []const u8) bool {
    const idx = std.sort.lowerBound(worktree.Entry, entries, dir_path, compareDirPrefixToEntry);
    if (idx >= entries.len) return false;
    const path = entries[idx].path;
    return path.len > dir_path.len and std.mem.startsWith(u8, path, dir_path) and path[dir_path.len] == '/';
}

fn installInDir(repo: Repo, dir: std.Io.Dir, name: []const u8, entry: worktree.Entry, data: []const u8) !void {
    var temp_buf: [512]u8 = undefined;
    const temporary = std.mem.print(&temp_buf, ".ugit-{s}.lock", .{name}) catch return error.UnsafeTreePath;
    var renamed = false;
    defer if (!renamed) dir.deleteFile(repo.io, temporary) catch |err| std.log.err("remove worktree lock: {s}", .{@errorName(err)});
    if (entry.mode == 0o120000) {
        if (data.len == 0 or data.len > 4096 or std.mem.findScalar(u8, data, 0) != null) return error.InvalidSymlink;
        try dir.symLink(repo.io, data, temporary, .{});
    } else {
        const file = try dir.createFile(repo.io, temporary, .{ .exclusive = true });
        defer file.close(repo.io);
        try file.writeStreamingAll(repo.io, data);
        try file.setPermissions(repo.io, if (entry.mode == 0o100755) .fromMode(0o755) else .fromMode(0o644));
    }
    try dir.rename(temporary, dir, name, repo.io);
    renamed = true;
}

fn installWithCache(repo: Repo, dir_cache: *worktree.DirCache, entry: worktree.Entry, data: []const u8) !void {
    if (dir_cache.resolveParent(entry.path)) |p| {
        try installInDir(repo, p.dir, p.name, entry, data);
    } else |err| switch (err) {
        error.FileNotFound => try worktree.install(repo, entry, data),
        else => return err,
    }
}

fn copyStatMeta(dst: *worktree.Entry, src: worktree.Entry) void {
    dst.ctime_sec = src.ctime_sec;
    dst.ctime_nsec = src.ctime_nsec;
    dst.mtime_sec = src.mtime_sec;
    dst.mtime_nsec = src.mtime_nsec;
    dst.dev = src.dev;
    dst.ino = src.ino;
    dst.uid = src.uid;
    dst.gid = src.gid;
    dst.file_size = src.file_size;
    dst.has_stat = src.has_stat;
}

pub fn reset(repo: Repo, oid: objects.Oid, hard: bool, update_head: bool) !void {
    const index_lock = try repo.git.createFile(repo.io, "index.lock", .{ .exclusive = true });
    defer index_lock.close(repo.io);
    var installed_index = false;
    defer if (!installed_index) repo.git.deleteFile(repo.io, "index.lock") catch |err| std.log.err("remove index lock: {s}", .{@errorName(err)});
    const previous_head = repo.resolve("HEAD") catch |err| switch (err) {
        error.UnknownRef => @as(objects.Oid, @splat(0)),
        else => return err,
    };
    const commit_oid = try graph.peel(repo, oid);
    const target = try worktree.tree(repo, commit_oid);
    defer worktree.free(repo, target);
    const old_idx = try worktree.indexWithMeta(repo);
    defer worktree.free(repo, old_idx.entries);
    const old = old_idx.entries;
    ensureSorted(old);

    var dir_cache = worktree.DirCache.init(repo);
    defer dir_cache.deinit();

    // Pass 1: verify every referenced blob and check worktree conflicts before changing any file.
    {
        var ti: usize = 0;
        var oi: usize = 0;
        while (ti < target.len or oi < old.len) {
            const cmp: std.math.Order = if (ti == target.len)
                .gt
            else if (oi == old.len)
                .lt
            else
                std.mem.order(u8, target[ti].path, old[oi].path);

            switch (cmp) {
                .lt => {
                    const entry = target[ti];
                    const object = try blob(repo, entry.oid);
                    defer repo.allocator.free(object.data);
                    if (object.kind != .blob) return error.InvalidTree;
                    if (!hard) {
                        const inspected = try worktree.inspectEntry(repo, &dir_cache, entry, null);
                        if (inspected.oid != null) return error.UntrackedConflict;
                    }
                    ti += 1;
                },
                .gt => {
                    const prev = old[oi];
                    if (!hard) {
                        const inspected = try worktree.inspectEntry(repo, &dir_cache, prev, old_idx.mtime_ns);
                        if (inspected.oid) |actual| {
                            if (!oidEqual(actual, prev.oid)) return error.WorktreeConflict;
                        }
                    }
                    oi += 1;
                },
                .eq => {
                    const entry = target[ti];
                    const prev = old[oi];
                    if (!hard and oidEqual(prev.oid, entry.oid) and prev.mode == entry.mode) {
                        copyStatMeta(&target[ti], prev);
                    } else {
                        const object = try blob(repo, entry.oid);
                        defer repo.allocator.free(object.data);
                        if (object.kind != .blob) return error.InvalidTree;
                        if (!hard) {
                            const inspected = try worktree.inspectEntry(repo, &dir_cache, prev, old_idx.mtime_ns);
                            const actual = inspected.oid orelse return error.WorktreeConflict;
                            if (!oidEqual(actual, prev.oid)) return error.WorktreeConflict;
                        }
                    }
                    ti += 1;
                    oi += 1;
                },
            }
        }
    }

    // Pass 2: remove files present in old index but absent from target tree.
    {
        var ti: usize = 0;
        var oi: usize = 0;
        while (oi < old.len) {
            const cmp: std.math.Order = if (ti == target.len)
                .gt
            else
                std.mem.order(u8, target[ti].path, old[oi].path);

            switch (cmp) {
                .lt => ti += 1,
                .eq => {
                    ti += 1;
                    oi += 1;
                },
                .gt => {
                    const prev = old[oi];
                    oi += 1;
                    const p = dir_cache.resolveParent(prev.path) catch |err| switch (err) {
                        error.FileNotFound, error.NotDir => continue,
                        else => return err,
                    };
                    p.dir.deleteFile(repo.io, p.name) catch |err| switch (err) {
                        error.FileNotFound => {},
                        else => return err,
                    };
                },
            }
        }
    }

    // Pass 3: install new or changed files from target tree.
    {
        var ti: usize = 0;
        var oi: usize = 0;
        while (ti < target.len) {
            const cmp: std.math.Order = if (oi == old.len)
                .lt
            else
                std.mem.order(u8, target[ti].path, old[oi].path);

            switch (cmp) {
                .gt => oi += 1,
                .lt => {
                    const entry = target[ti];
                    ti += 1;
                    const object = try blob(repo, entry.oid);
                    defer repo.allocator.free(object.data);
                    try installWithCache(repo, &dir_cache, entry, object.data);
                },
                .eq => {
                    const entry = target[ti];
                    const prev = old[oi];
                    ti += 1;
                    oi += 1;
                    if (!hard and oidEqual(prev.oid, entry.oid) and prev.mode == entry.mode) continue;
                    const object = try blob(repo, entry.oid);
                    defer repo.allocator.free(object.data);
                    try installWithCache(repo, &dir_cache, entry, object.data);
                },
            }
        }
    }

    try worktree.writeIndex(repo, target, index_lock);
    installed_index = true;
    if (update_head) {
        const head = try repo.head();
        defer if (head) |name| repo.allocator.free(name);
        var buf: [41]u8 = undefined;
        try repo.write(head orelse "HEAD", try std.mem.print(&buf, "{s}\n", .{objects.formatOid(commit_oid)}));
        try headLog(repo, previous_head, commit_oid, "reset: moving to requested revision");
    }
}

pub fn checkout(repo: Repo, name: []const u8) !void {
    const oid = try graph.peel(repo, try repo.resolve(name));
    const previous_oid = try repo.resolve("HEAD");
    const previous_name = try repo.head();
    defer if (previous_name) |value| repo.allocator.free(value);
    const message = try repo.allocator.print("checkout: moving from {s} to {s}", .{ if (previous_name) |value| value[11..] else "HEAD", name });
    defer repo.allocator.free(message);
    try reset(repo, oid, false, false);

    var branch_buf: [4096]u8 = undefined;
    const branch_path = std.mem.print(&branch_buf, "refs/heads/{s}", .{name}) catch return error.InvalidRef;
    const is_local_branch = if (Repo.validRef(branch_path)) blk: {
        _ = repo.resolve(branch_path) catch |err| switch (err) {
            error.UnknownRef => break :blk false,
            else => return err,
        };
        break :blk true;
    } else false;

    if (is_local_branch) {
        var head_buf: [4104]u8 = undefined;
        const head_line = std.mem.print(&head_buf, "ref: {s}\n", .{branch_path}) catch return error.InvalidRef;
        try repo.write("HEAD", head_line);
        try headLog(repo, previous_oid, oid, message);
        return;
    }
    var head_buf: [41]u8 = undefined;
    try repo.write("HEAD", try std.mem.print(&head_buf, "{s}\n", .{objects.formatOid(oid)}));
    try headLog(repo, previous_oid, oid, message);
}

pub fn checkoutNewBranch(repo: Repo, new_branch: []const u8, start_ref: ?[]const u8) !void {
    var branch_buf: [4096]u8 = undefined;
    const branch_path = std.mem.print(&branch_buf, "refs/heads/{s}", .{new_branch}) catch return error.InvalidRef;
    if (!Repo.validRef(branch_path)) return error.InvalidRef;
    if (repo.resolve(branch_path)) |_| {
        return error.RefAlreadyExists;
    } else |err| switch (err) {
        error.UnknownRef => {},
        else => return err,
    }
    const target_oid = try graph.peel(repo, try graph.resolveRev(repo, start_ref orelse "HEAD"));
    const previous_oid = repo.resolve("HEAD") catch |err| switch (err) {
        error.UnknownRef => @as(objects.Oid, @splat(0)),
        else => return err,
    };
    const previous_name = try repo.head();
    defer if (previous_name) |value| repo.allocator.free(value);
    const message = try repo.allocator.print("checkout: moving from {s} to {s}", .{
        if (previous_name) |value| value[11..] else "HEAD",
        new_branch,
    });
    defer repo.allocator.free(message);
    if (!oidEqual(previous_oid, target_oid)) {
        try reset(repo, target_oid, false, false);
    }
    var oid_buf: [41]u8 = undefined;
    try repo.write(branch_path, try std.mem.print(&oid_buf, "{s}\n", .{objects.formatOid(target_oid)}));
    var head_buf: [4104]u8 = undefined;
    const head_line = std.mem.print(&head_buf, "ref: {s}\n", .{branch_path}) catch return error.InvalidRef;
    try repo.write("HEAD", head_line);
    try headLog(repo, previous_oid, target_oid, message);
}

pub fn restore(repo: Repo) !void {
    const idx = try worktree.indexWithMeta(repo);
    defer worktree.free(repo, idx.entries);
    var dir_cache = worktree.DirCache.init(repo);
    defer dir_cache.deinit();

    var dirty_indices: std.ArrayList(usize) = .empty;
    defer dirty_indices.deinit(repo.allocator);

    for (idx.entries, 0..) |entry, i| {
        const inspected = try worktree.inspectEntry(repo, &dir_cache, entry, idx.mtime_ns);
        const is_clean = if (inspected.mode) |mode|
            if (inspected.oid) |actual_oid|
                mode == entry.mode and oidEqual(actual_oid, entry.oid)
            else
                false
        else
            false;
        if (is_clean) continue;
        const object = try blob(repo, entry.oid);
        defer repo.allocator.free(object.data);
        if (object.kind != .blob) return error.InvalidTree;
        try dirty_indices.append(repo.allocator, i);
    }
    for (dirty_indices.items) |i| {
        const entry = idx.entries[i];
        const object = try blob(repo, entry.oid);
        defer repo.allocator.free(object.data);
        try installWithCache(repo, &dir_cache, entry, object.data);
    }
}

pub fn clean(repo: Repo) !void {
    const entries = try worktree.index(repo);
    defer worktree.free(repo, entries);
    ensureSorted(entries);

    var matcher = try ignore.Matcher.init(repo);
    defer matcher.deinit();

    var walker = try repo.dir.walk(repo.allocator);
    defer Repo.finishWalk(&walker, repo.io);
    var directories: std.ArrayList([]u8) = .empty;
    defer {
        for (directories.items) |path| repo.allocator.free(path);
        directories.deinit(repo.allocator);
    }
    var visits: usize = 0;
    while (try walker.next(repo.io)) |entry| {
        visits += 1;
        if (visits > worktree.max_entries) return error.TooManyFiles;
        if (std.ascii.eqlIgnoreCase(entry.basename, ".git")) {
            if (entry.kind == .directory) walker.leave(repo.io);
            continue;
        }
        if (try matcher.isIgnored(entry.path, entry.kind == .directory)) {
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
            if (!hasTrackedDescendant(entries, entry.path)) {
                const copy = try repo.allocator.dupe(u8, entry.path);
                errdefer repo.allocator.free(copy);
                try directories.append(repo.allocator, copy);
            }
        } else if (std.sort.binarySearch(worktree.Entry, entries, entry.path, comparePathToEntry) == null) {
            // The entry's parent handle avoids following a replaced ancestor.
            try entry.dir.deleteFile(repo.io, entry.basename);
        }
    }
    var remaining = directories.items.len;
    while (remaining > 0) {
        remaining -= 1;
        const path = directories.items[remaining];
        const p = try worktree.parent(repo, path, false);
        defer p.dir.close(repo.io);
        p.dir.deleteDir(repo.io, p.name) catch |err| switch (err) {
            error.DirNotEmpty => {},
            else => return err,
        };
    }
}

fn blob(repo: Repo, oid: objects.Oid) !Repo.Object {
    if (repo.object(oid)) |object| return object else |err| switch (err) {
        error.UnknownObject => try transport.fetchMissing(repo, oid),
        else => return err,
    }
    return repo.object(oid);
}

fn headLog(repo: Repo, previous: objects.Oid, current: objects.Oid, message: []const u8) !void {
    const existing = repo.read("logs/HEAD") catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    defer if (existing) |bytes| repo.allocator.free(bytes);
    var output: std.Io.Writer.Allocating = .init(repo.allocator);
    defer output.deinit();
    if (existing) |bytes| try output.writer.writeAll(bytes);
    const timestamp = std.Io.Timestamp.now(repo.io, .real).toSeconds();
    try output.writer.print("{s} {s} ugit <ugit@localhost> {d} +0000\t{s}\n", .{ objects.formatOid(previous), objects.formatOid(current), timestamp, message });
    if (output.written().len > Repo.max_file_bytes) return error.ReflogTooLarge;
    try repo.write("logs/HEAD", output.written());
}
