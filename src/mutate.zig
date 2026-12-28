// SPDX-License-Identifier: GPL-3.0-only
//! Updater worktree transitions. Git metadata and worktree paths stay separate.
const std = @import("std");
const Repo = @import("Repo.zig");
const transport = @import("transport.zig");
const graph = @import("graph.zig");
const objects = @import("objects.zig");
const worktree = @import("worktree.zig");
const ignore = @import("ignore.zig");
const config = @import("config.zig");
const sparse = @import("sparse.zig");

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
    var created_temp = false;
    var renamed = false;
    defer if (created_temp and !renamed) dir.deleteFile(repo.io, temporary) catch |err| std.log.err("remove worktree lock: {s}", .{@errorName(err)});
    if (entry.mode == 0o120000) {
        if (data.len == 0 or data.len > 4096 or std.mem.findScalar(u8, data, 0) != null) return error.InvalidSymlink;
        try dir.symLink(repo.io, data, temporary, .{});
        created_temp = true;
    } else {
        const file = try dir.createFile(repo.io, temporary, .{ .exclusive = true });
        created_temp = true;
        defer file.close(repo.io);
        try file.writeStreamingAll(repo.io, data);
        try file.setPermissions(repo.io, if (entry.mode == 0o100755) .fromMode(0o755) else .fromMode(0o644));
    }
    try dir.rename(temporary, dir, name, repo.io);
    renamed = true;
}

fn pruneEmptyParents(repo: Repo, path: []const u8) void {
    var current = path;
    var depth: usize = 0;
    while (depth < 256) : (depth += 1) {
        const slash = std.mem.findScalarLast(u8, current, '/') orelse break;
        const dir_path = current[0..slash];
        const p = worktree.parent(repo, dir_path, false) catch break;
        defer p.dir.close(repo.io);
        p.dir.deleteDir(repo.io, p.name) catch break;
        current = dir_path;
    }
}

fn installWithCache(repo: Repo, dir_cache: *worktree.DirCache, entry: worktree.Entry, data: []const u8) !void {
    if (dir_cache.resolveParent(entry.path)) |p| {
        try installInDir(repo, p.dir, p.name, entry, data);
    } else |err| switch (err) {
        error.FileNotFound => try worktree.install(repo, entry, data),
        else => return err,
    }
}

fn unchanged(prev: worktree.Entry, entry: worktree.Entry) bool {
    return prev.sameContent(entry) and prev.skipWorktree() == entry.skipWorktree();
}

/// True when `entry` stays out of the worktree. Without sparse checkout, skip-worktree was set by hand;
/// Git then leaves the file alone only while its content in the index stays the same.
fn staysOut(is_sparse: bool, prev: worktree.Entry, entry: worktree.Entry) bool {
    return entry.skipWorktree() and (is_sparse or prev.sameContent(entry));
}

fn requireBlob(repo: Repo, oid: objects.Oid) !void {
    const object = try blob(repo, oid);
    defer repo.allocator.free(object.data);
    if (object.kind != .blob) return error.InvalidTree;
}

fn removeFile(repo: Repo, dir_cache: *worktree.DirCache, path: []const u8) !void {
    const p = dir_cache.resolveParent(path) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return,
        else => return err,
    };
    p.dir.deleteFile(repo.io, p.name) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    pruneEmptyParents(repo, path);
}

fn tryInstallFromReflinkSource(
    dst_repo: Repo,
    dst_cache: *worktree.DirCache,
    src_repo: Repo,
    src_cache: *worktree.DirCache,
    src_entries: []const worktree.Entry,
    src_mtime_ns: ?i96,
    entry: worktree.Entry,
    reflink_supported: *bool,
) !bool {
    if (!reflink_supported.*) return false;
    if (entry.mode != 0o100644 and entry.mode != 0o100755) return false;
    const idx = std.sort.binarySearch(worktree.Entry, src_entries, entry.path, comparePathToEntry) orelse return false;
    const src_entry = src_entries[idx];
    if (!oidEqual(src_entry.oid, entry.oid) or src_entry.mode != entry.mode) return false;
    const src_file = worktree.openCleanSourceFile(src_repo, src_cache, src_entry, src_mtime_ns) orelse return false;
    defer src_file.close(src_repo.io);

    const res: worktree.ReflinkResult = if (dst_cache.resolveParent(entry.path)) |p|
        try worktree.installFromReflink(dst_repo, p.dir, p.name, entry, src_file)
    else |err| switch (err) {
        error.FileNotFound => blk: {
            const p = try worktree.parent(dst_repo, entry.path, true);
            defer p.dir.close(dst_repo.io);
            break :blk try worktree.installFromReflink(dst_repo, p.dir, p.name, entry, src_file);
        },
        else => return err,
    };
    switch (res) {
        .cloned => return true,
        .unsupported => {
            reflink_supported.* = false;
            return false;
        },
        .failed => return false,
    }
}

/// Changes the worktree from the current index to `target` (sorted by path) and writes `target` as the
/// new index through `index_lock`. Unless `hard`, fails before the first change if that would lose local
/// changes. Files that the sparse checkout excludes are removed or not written.
pub fn applyTree(repo: Repo, target: []worktree.Entry, hard: bool, index_lock: std.Io.File) !void {
    return applyTreeWithReflinkSource(repo, target, hard, index_lock, null);
}

pub fn applyTreeWithReflinkSource(
    repo: Repo,
    target: []worktree.Entry,
    hard: bool,
    index_lock: std.Io.File,
    src_repo_opt: ?Repo,
) !void {
    const old_idx = try worktree.indexWithMeta(repo);
    defer worktree.free(repo, old_idx.entries);
    const old = old_idx.entries;
    ensureSorted(old);
    const is_sparse = try sparse.carryOver(repo, target, old);

    var src_entries: []worktree.Entry = &.{};
    var src_mtime_ns: ?i96 = null;
    var has_src_index = false;
    defer if (has_src_index) {
        if (src_repo_opt) |src_repo| worktree.free(src_repo, src_entries);
    };
    var src_dir_cache: ?worktree.DirCache = null;
    defer if (src_dir_cache) |*c| c.deinit();
    if (src_repo_opt) |src_repo| {
        if (worktree.indexWithMeta(src_repo)) |src_idx| {
            ensureSorted(src_idx.entries);
            src_entries = src_idx.entries;
            src_mtime_ns = src_idx.mtime_ns;
            has_src_index = true;
            src_dir_cache = worktree.DirCache.init(src_repo);
        } else |err| switch (err) {
            error.FileNotFound, error.InvalidIndex, error.UnsupportedIndexVersion => {},
            else => return err,
        }
    }

    var dir_cache = worktree.DirCache.init(repo);
    defer dir_cache.deinit();

    // Pass 1: verify every needed blob and check worktree conflicts before changing any file.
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
                    ti += 1;
                    if (entry.skipWorktree()) continue;
                    try requireBlob(repo, entry.oid);
                    if (!hard) {
                        const inspected = try worktree.inspectFile(repo, &dir_cache, entry, null);
                        if (inspected.oid != null) return error.UntrackedConflict;
                    }
                },
                .gt => {
                    const prev = old[oi];
                    oi += 1;
                    if (!hard) {
                        const inspected = try worktree.inspectFile(repo, &dir_cache, prev, old_idx.mtime_ns);
                        if (inspected.oid) |actual| {
                            if (!oidEqual(actual, prev.oid)) return error.WorktreeConflict;
                        }
                    }
                },
                .eq => {
                    const entry = target[ti];
                    const prev = old[oi];
                    ti += 1;
                    oi += 1;
                    if (!hard and unchanged(prev, entry)) continue;
                    const stays_out = staysOut(is_sparse, prev, entry);
                    if (!stays_out) try requireBlob(repo, entry.oid);
                    if (!hard) {
                        const inspected = try worktree.inspectFile(repo, &dir_cache, prev, old_idx.mtime_ns);
                        if (inspected.oid) |actual| {
                            if (!oidEqual(actual, prev.oid)) return error.WorktreeConflict;
                        } else if (!stays_out and !prev.skipWorktree()) return error.WorktreeConflict;
                    }
                },
            }
        }
    }

    // Pass 2: remove files that leave the index or the sparse checkout.
    var removed_any = false;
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
                    const prev = old[oi];
                    if (is_sparse and target[ti].skipWorktree() and !prev.skipWorktree()) {
                        try removeFile(repo, &dir_cache, prev.path);
                        removed_any = true;
                    }
                    ti += 1;
                    oi += 1;
                },
                .gt => {
                    try removeFile(repo, &dir_cache, old[oi].path);
                    oi += 1;
                    removed_any = true;
                },
            }
        }
    }
    if (removed_any) {
        dir_cache.clear();
    }

    // Pass 3: install new or changed files from target tree (preferring reflink from src_repo).
    var reflink_supported = has_src_index;
    {
        var ti: usize = 0;
        var oi: usize = 0;
        while (ti < target.len) {
            const cmp: std.math.Order = if (oi == old.len)
                .lt
            else
                std.mem.order(u8, target[ti].path, old[oi].path);
            if (cmp == .gt) {
                oi += 1;
                continue;
            }
            const entry = &target[ti];
            ti += 1;
            if (cmp == .eq) {
                const prev = old[oi];
                oi += 1;
                if (!hard and unchanged(prev, entry.*)) continue;
                if (staysOut(is_sparse, prev, entry.*)) continue;
            } else if (entry.skipWorktree()) continue;
            var installed_via_reflink = false;
            if (reflink_supported) {
                if (src_repo_opt) |src_repo| {
                    if (src_dir_cache) |*sc| {
                        installed_via_reflink = try tryInstallFromReflinkSource(repo, &dir_cache, src_repo, sc, src_entries, src_mtime_ns, entry.*, &reflink_supported);
                    }
                }
            }
            if (!installed_via_reflink) {
                const object = try blob(repo, entry.oid);
                defer repo.allocator.free(object.data);
                try installWithCache(repo, &dir_cache, entry.*, object.data);
            }
            try worktree.recordStat(repo, &dir_cache, entry);
        }
    }

    try worktree.writeIndex(repo, target, index_lock);
}

pub fn reset(repo: Repo, oid: objects.Oid, hard: bool, update_head: bool) !void {
    return resetWithReflinkSource(repo, oid, hard, update_head, null);
}

pub fn resetWithReflinkSource(
    repo: Repo,
    oid: objects.Oid,
    hard: bool,
    update_head: bool,
    src_repo_opt: ?Repo,
) !void {
    var lock_buf: [4096]u8 = undefined;
    const lock_path = try repo.indexLockPath(&lock_buf);
    const idx_dir = repo.indexBaseDir();
    const index_lock = try idx_dir.createFile(repo.io, lock_path, .{ .exclusive = true });
    defer index_lock.close(repo.io);
    var installed_index = false;
    defer if (!installed_index) idx_dir.deleteFile(repo.io, lock_path) catch |err| std.log.err("remove index lock: {s}", .{@errorName(err)});
    const previous_head = repo.resolve("HEAD") catch |err| switch (err) {
        error.UnknownRef => @as(objects.Oid, @splat(0)),
        else => return err,
    };
    const commit_oid = try graph.peel(repo, oid);
    const target = try worktree.tree(repo, commit_oid);
    defer worktree.free(repo, target);
    try applyTreeWithReflinkSource(repo, target, hard, index_lock, src_repo_opt);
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
    return checkoutWithOptions(repo, name, false, false);
}

pub fn checkoutWithOptions(repo: Repo, name: []const u8, detach: bool, force: bool) !void {
    var branch_buf: [4096]u8 = undefined;
    const branch_path = std.mem.print(&branch_buf, "refs/heads/{s}", .{name}) catch "";
    const local_branch_oid: ?objects.Oid = if (!detach and branch_path.len > 0 and Repo.validRef(branch_path))
        (repo.resolveExactRef(branch_path) catch |err| switch (err) {
            error.UnknownRef, error.InvalidRef => null,
            else => return err,
        })
    else
        null;

    const oid = if (local_branch_oid) |boid|
        try graph.peel(repo, boid)
    else
        try graph.peel(repo, try graph.resolveRev(repo, name));
    const previous_oid = repo.resolve("HEAD") catch |err| switch (err) {
        error.UnknownRef => @as(objects.Oid, @splat(0)),
        else => return err,
    };
    const previous_name = try repo.head();
    defer if (previous_name) |value| repo.allocator.free(value);
    const message = try repo.allocator.print("checkout: moving from {s} to {s}", .{ if (previous_name) |value| value[11..] else "HEAD", name });
    defer repo.allocator.free(message);
    try reset(repo, oid, force, false);

    if (local_branch_oid != null) {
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

pub fn deleteBranch(repo: Repo, name: []const u8, force: bool) !void {
    var ref_buf: [4096]u8 = undefined;
    const ref_path = std.mem.print(&ref_buf, "refs/heads/{s}", .{name}) catch return error.InvalidRef;
    if (!Repo.validRef(ref_path)) return error.InvalidRef;

    const current_head = try repo.head();
    defer if (current_head) |h| repo.allocator.free(h);
    if (current_head) |h| {
        if (std.mem.eql(u8, h, ref_path)) return error.InvalidRef;
    }

    const branch_oid = try repo.resolve(ref_path);
    if (!force) {
        const head_oid = try repo.resolve("HEAD");
        if (!try graph.contains(repo, branch_oid, head_oid)) return error.UnmergedBranch;
    }
    try repo.deleteRef(ref_path);
}

pub fn renameBranch(repo: Repo, old_name: ?[]const u8, new_name: []const u8) !void {
    const current_head = try repo.head();
    defer if (current_head) |h| repo.allocator.free(h);

    var old_buf: [4096]u8 = undefined;
    const old_ref: []const u8 = if (old_name) |name|
        std.mem.print(&old_buf, "refs/heads/{s}", .{name}) catch return error.InvalidRef
    else
        current_head orelse return error.DetachedHead;
    if (!Repo.validRef(old_ref)) return error.InvalidRef;

    var new_buf: [4096]u8 = undefined;
    const new_ref = std.mem.print(&new_buf, "refs/heads/{s}", .{new_name}) catch return error.InvalidRef;
    if (!Repo.validRef(new_ref)) return error.InvalidRef;

    const oid = try repo.resolve(old_ref);
    if (std.mem.eql(u8, old_ref, new_ref)) return;

    if (repo.resolve(new_ref)) |_| {
        return error.RefAlreadyExists;
    } else |err| switch (err) {
        error.UnknownRef => {},
        else => return err,
    }

    var oid_buf: [41]u8 = undefined;
    try repo.write(new_ref, try std.mem.print(&oid_buf, "{s}\n", .{objects.formatOid(oid)}));
    if (current_head) |h| {
        if (std.mem.eql(u8, h, old_ref)) {
            var head_buf: [4104]u8 = undefined;
            const head_line = std.mem.print(&head_buf, "ref: {s}\n", .{new_ref}) catch return error.InvalidRef;
            try repo.write("HEAD", head_line);
        }
    }
    try repo.deleteRef(old_ref);
}

pub fn createTag(repo: Repo, name: []const u8, target_rev: ?[]const u8, annotated: bool, message: ?[]const u8) !void {
    var ref_buf: [4096]u8 = undefined;
    const ref_path = std.mem.print(&ref_buf, "refs/tags/{s}", .{name}) catch return error.InvalidRef;
    if (!Repo.validRef(ref_path)) return error.InvalidRef;

    if (repo.resolve(ref_path)) |_| {
        return error.RefAlreadyExists;
    } else |err| switch (err) {
        error.UnknownRef => {},
        else => return err,
    }

    const target_oid = try graph.resolveRev(repo, target_rev orelse "HEAD");
    if (!annotated) {
        var oid_buf: [41]u8 = undefined;
        try repo.write(ref_path, try std.mem.print(&oid_buf, "{s}\n", .{objects.formatOid(target_oid)}));
        return;
    }

    const target_obj = try repo.object(target_oid);
    defer repo.allocator.free(target_obj.data);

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
    const msg = message orelse "";

    var tag_out: std.Io.Writer.Allocating = .init(repo.allocator);
    defer tag_out.deinit();
    try tag_out.writer.print(
        "object {s}\ntype {s}\ntag {s}\ntagger {s} <{s}> {d} +0000\n\n{s}",
        .{ objects.formatOid(target_oid), @tagName(target_obj.kind), name, user_name, user_email, timestamp, msg },
    );
    if (msg.len > 0 and msg[msg.len - 1] != '\n') {
        try tag_out.writer.writeByte('\n');
    }

    const tag_oid = try repo.storeObject(.tag, tag_out.written());
    var oid_buf: [41]u8 = undefined;
    try repo.write(ref_path, try std.mem.print(&oid_buf, "{s}\n", .{objects.formatOid(tag_oid)}));
}

pub fn deleteTag(repo: Repo, name: []const u8) !void {
    var ref_buf: [4096]u8 = undefined;
    const ref_path = std.mem.print(&ref_buf, "refs/tags/{s}", .{name}) catch return error.InvalidRef;
    if (!Repo.validRef(ref_path)) return error.InvalidRef;
    _ = try repo.resolve(ref_path);
    try repo.deleteRef(ref_path);
}

pub fn mergeFastForward(repo: Repo, target_rev: []const u8) !void {
    const target_oid = try graph.resolveRev(repo, target_rev);
    const head_oid = try repo.resolve("HEAD");
    const target_commit = try graph.peel(repo, target_oid);
    const head_commit = try graph.peel(repo, head_oid);

    if (try graph.contains(repo, target_commit, head_commit)) return;
    if (!try graph.contains(repo, head_commit, target_commit)) return error.NonFastForward;
    try reset(repo, target_commit, false, true);
}

pub fn restore(repo: Repo) !void {
    const idx = try worktree.indexWithMeta(repo);
    defer worktree.free(repo, idx.entries);
    var dir_cache = worktree.DirCache.init(repo);
    defer dir_cache.deinit();

    var dirty_indices: std.ArrayList(usize) = .empty;
    defer dirty_indices.deinit(repo.allocator);

    for (idx.entries, 0..) |entry, i| {
        if (entry.skipWorktree()) continue;
        const inspected = try worktree.inspectFile(repo, &dir_cache, entry, idx.mtime_ns);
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

test "branch delete/rename, tag create/delete, and mergeFastForward compile and operate cleanly" {
    const pack = @import("pack.zig");
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, ".git", .default_dir);

    const dir = try tmp.dir.openDir(io, ".", .{ .iterate = true });
    defer dir.close(io);
    const git = try dir.openDir(io, ".git", .{ .iterate = true });
    defer git.close(io);
    const common = try git.openDir(io, ".", .{ .iterate = true });
    defer common.close(io);
    const packs = try allocator.create(pack.Cache);
    packs.* = .init;
    defer {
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

    const empty_tree = try repo.storeObject(.tree, "");
    var c1_buf: [256]u8 = undefined;
    const c1_data = try std.mem.print(
        &c1_buf,
        "tree {s}\nauthor T <t@e> 100 +0000\ncommitter T <t@e> 100 +0000\n\nc1\n",
        .{objects.formatOid(empty_tree)},
    );
    const c1 = try repo.storeObject(.commit, c1_data);

    var c2_buf: [320]u8 = undefined;
    const c2_data = try std.mem.print(
        &c2_buf,
        "tree {s}\nparent {s}\nauthor T <t@e> 200 +0000\ncommitter T <t@e> 200 +0000\n\nc2\n",
        .{ objects.formatOid(empty_tree), objects.formatOid(c1) },
    );
    const c2 = try repo.storeObject(.commit, c2_data);

    var oid_buf: [41]u8 = undefined;
    try repo.write("refs/heads/main", try std.mem.print(&oid_buf, "{s}\n", .{objects.formatOid(c1)}));
    try repo.write("refs/heads/feat", try std.mem.print(&oid_buf, "{s}\n", .{objects.formatOid(c2)}));
    try repo.write("HEAD", "ref: refs/heads/main\n");
    try repo.write("config", "[user]\n\tname = Alice\n\temail = alice@example.invalid\n");

    // Unmerged branch delete fails without force.
    try std.testing.expectError(error.UnmergedBranch, deleteBranch(repo, "feat", false));
    // Current branch delete fails even with force.
    try std.testing.expectError(error.InvalidRef, deleteBranch(repo, "main", true));

    // Rename current branch and rename back.
    try renameBranch(repo, null, "trunk");
    const head_after = try repo.head();
    defer if (head_after) |h| allocator.free(h);
    try std.testing.expectEqualStrings("refs/heads/trunk", head_after orelse return error.TestUnexpectedResult);
    try renameBranch(repo, "trunk", "main");

    // Lightweight and annotated tags.
    try createTag(repo, "v1.0", null, false, null);
    try std.testing.expectEqual(c1, try repo.resolve("refs/tags/v1.0"));
    try std.testing.expectError(error.RefAlreadyExists, createTag(repo, "v1.0", null, false, null));
    try deleteTag(repo, "v1.0");
    try std.testing.expectError(error.UnknownRef, repo.resolve("refs/tags/v1.0"));

    try createTag(repo, "v1.0-ann", "feat", true, "release 1.0");
    const tag_oid = try repo.resolve("refs/tags/v1.0-ann");
    const tag_obj = try repo.object(tag_oid);
    defer allocator.free(tag_obj.data);
    try std.testing.expectEqual(objects.Kind.tag, tag_obj.kind);
    try std.testing.expect(std.mem.find(u8, tag_obj.data, "tagger Alice <alice@example.invalid> ") != null);
    try std.testing.expect(std.mem.endsWith(u8, tag_obj.data, "\n\nrelease 1.0\n"));
    try std.testing.expectEqual(c2, try graph.peel(repo, tag_oid));
    try deleteTag(repo, "v1.0-ann");

    // Fast-forward merge main -> feat, then safe delete of merged branch feat.
    try mergeFastForward(repo, "feat");
    try std.testing.expectEqual(c2, try repo.resolve("HEAD"));
    try deleteBranch(repo, "feat", false);
    try std.testing.expectError(error.UnknownRef, repo.resolve("refs/heads/feat"));
}
