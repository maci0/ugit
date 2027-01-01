// SPDX-License-Identifier: GPL-3.0-only
//! Linked worktree lifecycle: list, add, unlock, remove, and prune.
const std = @import("std");
const Repo = @import("Repo.zig");
const config = @import("config.zig");
const graph = @import("graph.zig");
const mutate = @import("mutate.zig");
const objects = @import("objects.zig");
const worktree = @import("worktree.zig");

pub const max_worktrees: usize = 1024;
const max_meta_file_bytes: usize = 4096;
const max_delete_entries: usize = worktree.max_entries;

pub const AddOptions = struct {
    detach: bool = false,
    new_branch: ?[]const u8 = null,
    quiet: bool = false,
};

const HeadState = struct {
    oid: ?objects.Oid,
    branch: ?[]const u8,
};

const FoundWorktree = struct {
    id: []const u8,
    wt_path: []const u8,
};

fn trimTrailingSlashes(path: []const u8) []const u8 {
    var end = path.len;
    while (end > 1 and path[end - 1] == '/') {
        end -= 1;
    }
    return path[0..end];
}

fn stripGitSuffix(gitdir: []const u8) []const u8 {
    if (std.mem.endsWith(u8, gitdir, "/.git")) {
        if (gitdir.len > 5) return gitdir[0 .. gitdir.len - 5];
        return "/";
    }
    return gitdir;
}

fn pathBasename(path: []const u8) []const u8 {
    const trimmed = trimTrailingSlashes(path);
    const slash = std.mem.findScalarLast(u8, trimmed, '/') orelse return trimmed;
    return trimmed[slash + 1 ..];
}

fn splitAbsolutePath(path: []const u8) !struct { parent: []const u8, name: []const u8 } {
    const trimmed = trimTrailingSlashes(path);
    if (trimmed.len <= 1 or trimmed[0] != '/') return error.InvalidPath;
    const slash = std.mem.findScalarLast(u8, trimmed, '/') orelse return error.InvalidPath;
    const name = trimmed[slash + 1 ..];
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.InvalidPath;
    const parent = if (slash == 0) "/" else trimmed[0..slash];
    return .{ .parent = parent, .name = name };
}

fn isMainBare(repo: Repo) bool {
    if (repo.is_bare) return true;
    const cfg = repo.common.readFileAlloc(repo.io, "config", repo.allocator, .limited(64 * 1024)) catch return false;
    defer repo.allocator.free(cfg);
    return config.isTrue(config.value(cfg, "core", "bare"));
}

fn mainWorktreePath(repo: Repo, buf: *[std.Io.Dir.max_path_bytes]u8) ![]const u8 {
    const common_len = try repo.common.realPath(repo.io, buf);
    const common_path = buf[0..common_len];
    if (isMainBare(repo)) return common_path;
    if (std.mem.endsWith(u8, common_path, "/.git")) {
        return stripGitSuffix(common_path);
    }
    const dir_len = try repo.dir.realPath(repo.io, buf);
    return buf[0..dir_len];
}

fn readHeadState(repo: Repo, head_dir: std.Io.Dir, branch_buf: *[4096]u8) !HeadState {
    const raw = try head_dir.readFileAlloc(repo.io, "HEAD", repo.allocator, .limited(max_meta_file_bytes));
    defer repo.allocator.free(raw);
    const trimmed = std.mem.trim(u8, raw, "\r\n");
    if (std.mem.startsWith(u8, trimmed, "ref: ")) {
        const ref_name = std.mem.trim(u8, trimmed[5..], "\r\n");
        if (!Repo.validRef(ref_name) or ref_name.len > branch_buf.len) return error.InvalidRef;
        @memcpy(branch_buf[0..ref_name.len], ref_name);
        const oid: ?objects.Oid = repo.resolve(ref_name) catch |err| switch (err) {
            error.UnknownRef => null,
            else => return err,
        };
        return .{ .oid = oid, .branch = branch_buf[0..ref_name.len] };
    }
    const oid = try objects.parseOid(trimmed);
    return .{ .oid = oid, .branch = null };
}

fn stringLess(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// Caller frees each slice and the outer slice with `allocator`.
fn collectWorktreeIds(allocator: std.mem.Allocator, io: std.Io, worktrees_dir: std.Io.Dir) ![][]u8 {
    var ids: std.ArrayList([]u8) = .empty;
    errdefer {
        for (ids.items) |item| allocator.free(item);
        ids.deinit(allocator);
    }
    var iter = worktrees_dir.iterate();
    var visits: usize = 0;
    while (try iter.next(io)) |entry| {
        visits += 1;
        if (visits > max_worktrees) return error.TooManyWorktrees;
        if (entry.kind != .directory) continue;
        if (!Repo.validPath(entry.name)) continue;
        const copy = try allocator.dupe(u8, entry.name);
        errdefer allocator.free(copy);
        try ids.append(allocator, copy);
    }
    std.mem.sort([]u8, ids.items, {}, stringLess);
    return ids.toOwnedSlice(allocator);
}

fn freeWorktreeIds(allocator: std.mem.Allocator, ids: [][]u8) void {
    for (ids) |item| allocator.free(item);
    allocator.free(ids);
}

fn writeSmallFile(io: std.Io, dir: std.Io.Dir, name: []const u8, data: []const u8, exclusive: bool) !void {
    const file = try dir.createFile(io, name, .{ .exclusive = exclusive, .truncate = true });
    defer file.close(io);
    try file.writeStreamingAll(io, data);
}

fn isBranchCheckedOut(repo: Repo, branch_ref: []const u8) !bool {
    var branch_buf: [4096]u8 = undefined;
    if (!isMainBare(repo)) {
        if (readHeadState(repo, repo.common, &branch_buf)) |main_head| {
            if (main_head.branch) |b| {
                if (std.mem.eql(u8, b, branch_ref)) return true;
            }
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
    }

    const worktrees_dir = repo.common.openDir(repo.io, "worktrees", .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer worktrees_dir.close(repo.io);

    var iter = worktrees_dir.iterate();
    var visits: usize = 0;
    while (try iter.next(repo.io)) |entry| {
        visits += 1;
        if (visits > max_worktrees) return error.TooManyWorktrees;
        if (entry.kind != .directory or !Repo.validPath(entry.name)) continue;
        const wt_meta = worktrees_dir.openDir(repo.io, entry.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => continue,
            else => return err,
        };
        defer wt_meta.close(repo.io);
        const wt_head = readHeadState(repo, wt_meta, &branch_buf) catch |err| switch (err) {
            error.FileNotFound, error.InvalidRef, error.InvalidOid => continue,
            else => return err,
        };
        if (wt_head.branch) |b| {
            if (std.mem.eql(u8, b, branch_ref)) return true;
        }
    }
    return false;
}

fn resolveExistingDirPath(io: std.Io, path: []const u8, buf: *[std.Io.Dir.max_path_bytes]u8) !?[]const u8 {
    const dir = std.Io.Dir.cwd().openDir(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => return err,
    };
    defer dir.close(io);
    const len = try dir.realPath(io, buf);
    return buf[0..len];
}

fn findWorktreeId(
    repo: Repo,
    worktrees_dir: std.Io.Dir,
    path: []const u8,
    id_buf: *[256]u8,
    wt_path_buf: *[std.Io.Dir.max_path_bytes]u8,
) !FoundWorktree {
    var abs_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const maybe_abs = try resolveExistingDirPath(repo.io, path, &abs_buf);
    const norm_path = trimTrailingSlashes(path);

    const ids = try collectWorktreeIds(repo.allocator, repo.io, worktrees_dir);
    defer freeWorktreeIds(repo.allocator, ids);

    for (ids) |id| {
        const wt_meta = worktrees_dir.openDir(repo.io, id, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => continue,
            else => return err,
        };
        defer wt_meta.close(repo.io);

        const gitdir_raw = wt_meta.readFileAlloc(repo.io, "gitdir", repo.allocator, .limited(max_meta_file_bytes)) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer repo.allocator.free(gitdir_raw);

        const gitdir_trimmed = std.mem.trimEnd(u8, gitdir_raw, "\r\n");
        const wt_path = trimTrailingSlashes(stripGitSuffix(gitdir_trimmed));

        const matched_abs = if (maybe_abs) |abs| std.mem.eql(u8, abs, wt_path) else false;
        const matched_raw = std.mem.eql(u8, norm_path, wt_path) or std.mem.eql(u8, norm_path, id);
        if (matched_abs or matched_raw) {
            if (id.len > id_buf.len or wt_path.len > wt_path_buf.len) return error.InvalidPath;
            @memcpy(id_buf[0..id.len], id);
            @memcpy(wt_path_buf[0..wt_path.len], wt_path);
            return .{
                .id = id_buf[0..id.len],
                .wt_path = wt_path_buf[0..wt_path.len],
            };
        }
    }
    return error.WorktreeNotFound;
}

fn openSubParent(io: std.Io, root: std.Io.Dir, rel_path: []const u8) !struct { dir: std.Io.Dir, name: []const u8 } {
    var dir = try root.openDir(io, ".", .{});
    errdefer dir.close(io);
    var parts = std.mem.splitScalar(u8, rel_path, '/');
    var name = parts.next() orelse return error.InvalidPath;
    while (parts.next()) |next| {
        const child = try dir.openDir(io, name, .{ .follow_symlinks = false });
        dir.close(io);
        // misra-lint: allow use_after_close This assigns the newly opened child handle; it does not use the closed parent.
        dir = child;
        name = next;
    }
    return .{ .dir = dir, .name = name };
}

/// Iteratively deletes `name` inside `parent_dir` without following symlinks.
fn deleteTreeIterative(allocator: std.mem.Allocator, io: std.Io, parent_dir: std.Io.Dir, name: []const u8) !void {
    const target = parent_dir.openDir(io, name, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        error.NotDir => {
            parent_dir.deleteFile(io, name) catch |del_err| switch (del_err) {
                error.FileNotFound => return,
                else => return del_err,
            };
            return;
        },
        else => return err,
    };
    {
        defer target.close(io);
        var walker = try target.walk(allocator);
        defer Repo.finishWalk(&walker, io);

        var directories: std.ArrayList([]u8) = .empty;
        defer {
            for (directories.items) |d| allocator.free(d);
            directories.deinit(allocator);
        }

        var visits: usize = 0;
        while (try walker.next(io)) |entry| {
            visits += 1;
            if (visits > max_delete_entries) return error.TooManyFiles;
            if (entry.kind == .directory) {
                const copy = try allocator.dupe(u8, entry.path);
                errdefer allocator.free(copy);
                try directories.append(allocator, copy);
            } else {
                entry.dir.deleteFile(io, entry.basename) catch |err| switch (err) {
                    error.FileNotFound => {},
                    else => return err,
                };
            }
        }

        var remaining = directories.items.len;
        while (remaining > 0) {
            remaining -= 1;
            const p = try openSubParent(io, target, directories.items[remaining]);
            defer p.dir.close(io);
            p.dir.deleteDir(io, p.name) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            };
        }
    }
    parent_dir.deleteDir(io, name) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

fn deleteAbsoluteTree(allocator: std.mem.Allocator, io: std.Io, abs_path: []const u8) !void {
    const split = try splitAbsolutePath(abs_path);
    const parent_dir = std.Io.Dir.cwd().openDir(io, split.parent, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return,
        else => return err,
    };
    defer parent_dir.close(io);
    try deleteTreeIterative(allocator, io, parent_dir, split.name);
}

fn isWorktreeDirty(repo: Repo, wt_path: []const u8) !bool {
    const wt_repo = Repo.open(repo.allocator, repo.io, wt_path) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return false,
        else => return err,
    };
    defer wt_repo.close();

    const idx = try worktree.indexWithMeta(wt_repo);
    defer worktree.free(wt_repo, idx.entries);

    var dir_cache = worktree.DirCache.init(wt_repo);
    defer dir_cache.deinit();

    var tracked_set: std.StringHashMapUnmanaged(void) = .empty;
    defer tracked_set.deinit(wt_repo.allocator);
    try tracked_set.ensureTotalCapacity(wt_repo.allocator, std.math.cast(u32, idx.entries.len) orelse return error.TooManyFiles);

    for (idx.entries) |entry| {
        tracked_set.putAssumeCapacity(entry.path, {});
        const inspected = try worktree.inspectEntry(wt_repo, &dir_cache, entry, idx.mtime_ns);
        const mode = inspected.mode orelse return true;
        const oid = inspected.oid orelse return true;
        if (mode != entry.mode or !std.mem.eql(u8, &oid, &entry.oid)) return true;
    }

    var walker = try wt_repo.dir.walk(wt_repo.allocator);
    defer Repo.finishWalk(&walker, wt_repo.io);
    var visits: usize = 0;
    while (try walker.next(wt_repo.io)) |entry| {
        visits += 1;
        if (visits > worktree.max_entries) return error.TooManyFiles;
        if (std.ascii.eqlIgnoreCase(entry.basename, ".git")) {
            if (entry.kind == .directory) walker.leave(wt_repo.io);
            continue;
        }
        if (entry.kind == .directory) continue;
        if (!tracked_set.contains(entry.path)) return true;
    }
    return false;
}

/// Writes `git worktree list --porcelain` output to `writer`.
pub fn listPorcelain(repo: Repo, writer: *std.Io.Writer) !void {
    return listPorcelainWithSep(repo, '\n', writer);
}

/// Writes `git worktree list --porcelain` (sep = '\n') or `--porcelain -z` (sep = 0) output.
pub fn listPorcelainWithSep(repo: Repo, sep: u8, writer: *std.Io.Writer) !void {
    var main_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const main_path = try mainWorktreePath(repo, &main_buf);

    const main_bare = isMainBare(repo);
    var branch_buf: [4096]u8 = undefined;
    const zero_oid: objects.Oid = @splat(0);

    try writer.print("worktree {s}{c}", .{ main_path, sep });
    if (main_bare) {
        try writer.print("bare{c}", .{sep});
    } else {
        const main_head = try readHeadState(repo, repo.common, &branch_buf);
        try writer.print("HEAD {s}{c}", .{ objects.formatOid(main_head.oid orelse zero_oid), sep });
        if (main_head.branch) |b| {
            try writer.print("branch {s}{c}", .{ b, sep });
        } else {
            try writer.print("detached{c}", .{sep});
        }
    }
    try writer.writeByte(sep);

    const worktrees_dir = repo.common.openDir(repo.io, "worktrees", .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer worktrees_dir.close(repo.io);

    const ids = try collectWorktreeIds(repo.allocator, repo.io, worktrees_dir);
    defer freeWorktreeIds(repo.allocator, ids);

    for (ids) |id| {
        const wt_meta = worktrees_dir.openDir(repo.io, id, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => continue,
            else => return err,
        };
        defer wt_meta.close(repo.io);

        const gitdir_raw = wt_meta.readFileAlloc(repo.io, "gitdir", repo.allocator, .limited(max_meta_file_bytes)) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer repo.allocator.free(gitdir_raw);

        const gitdir_trimmed = std.mem.trimEnd(u8, gitdir_raw, "\r\n");
        const wt_path = stripGitSuffix(gitdir_trimmed);

        const wt_head = try readHeadState(repo, wt_meta, &branch_buf);

        try writer.print("worktree {s}{c}", .{ wt_path, sep });
        try writer.print("HEAD {s}{c}", .{ objects.formatOid(wt_head.oid orelse zero_oid), sep });
        if (wt_head.branch) |b| {
            try writer.print("branch {s}{c}", .{ b, sep });
        } else {
            try writer.print("detached{c}", .{sep});
        }

        const locked_bytes: ?[]u8 = wt_meta.readFileAlloc(repo.io, "locked", repo.allocator, .limited(max_meta_file_bytes)) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (locked_bytes) |bytes| {
            defer repo.allocator.free(bytes);
            const reason = std.mem.trimEnd(u8, bytes, "\r\n");
            if (reason.len > 0) {
                try writer.print("locked {s}{c}", .{ reason, sep });
            } else {
                try writer.print("locked{c}", .{sep});
            }
        } else {
            const exists = if (std.Io.Dir.cwd().openDir(repo.io, wt_path, .{})) |d| blk: {
                d.close(repo.io);
                break :blk true;
            } else |err| switch (err) {
                error.FileNotFound, error.NotDir => false,
                else => return err,
            };
            if (!exists) {
                try writer.print("prunable gitdir file points to non-existent location{c}", .{sep});
            }
        }
        try writer.writeByte(sep);
    }
}

/// Returns the worktree path where `ref_name` (e.g. `refs/heads/main`) is checked out, or null.
/// Caller frees the returned slice.
pub fn branchWorktreePath(repo: Repo, ref_name: []const u8) !?[]u8 {
    var main_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const main_path = try mainWorktreePath(repo, &main_buf);

    var branch_buf: [4096]u8 = undefined;
    if (!isMainBare(repo)) {
        const main_head = try readHeadState(repo, repo.common, &branch_buf);
        if (main_head.branch) |b| {
            if (std.mem.eql(u8, b, ref_name)) {
                return try repo.allocator.dupe(u8, main_path);
            }
        }
    }

    const worktrees_dir = repo.common.openDir(repo.io, "worktrees", .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer worktrees_dir.close(repo.io);

    const ids = try collectWorktreeIds(repo.allocator, repo.io, worktrees_dir);
    defer freeWorktreeIds(repo.allocator, ids);

    for (ids) |id| {
        const wt_meta = worktrees_dir.openDir(repo.io, id, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => continue,
            else => return err,
        };
        defer wt_meta.close(repo.io);

        const wt_head = try readHeadState(repo, wt_meta, &branch_buf);
        if (wt_head.branch) |b| {
            if (std.mem.eql(u8, b, ref_name)) {
                const gitdir_raw = wt_meta.readFileAlloc(repo.io, "gitdir", repo.allocator, .limited(max_meta_file_bytes)) catch |err| switch (err) {
                    error.FileNotFound => continue,
                    else => return err,
                };
                defer repo.allocator.free(gitdir_raw);
                const gitdir_trimmed = std.mem.trimEnd(u8, gitdir_raw, "\r\n");
                return try repo.allocator.dupe(u8, stripGitSuffix(gitdir_trimmed));
            }
        }
    }
    return null;
}

/// Creates a new linked worktree at `path` checked out at `rev` (or `HEAD`).
pub fn add(repo: Repo, path: []const u8, rev: ?[]const u8, opts: AddOptions) !void {
    if (path.len == 0 or path.len > std.Io.Dir.max_path_bytes) return error.InvalidPath;
    if (std.mem.findAny(u8, path, "\x00\r\n") != null) return error.InvalidPath;
    if (opts.detach and opts.new_branch != null) return error.InvalidArguments;

    const resolved = try graph.resolveRev(repo, rev orelse "HEAD");
    const target_commit = try graph.peel(repo, resolved);

    const HeadMode = union(enum) {
        detached,
        new_branch: []const u8,
        existing_branch: []const u8,
    };

    var branch_buf: [4096]u8 = undefined;
    const head_mode: HeadMode = blk: {
        if (opts.detach) break :blk .detached;
        if (opts.new_branch) |new_branch| {
            const ref_path = std.mem.print(&branch_buf, "refs/heads/{s}", .{new_branch}) catch return error.InvalidRef;
            if (!Repo.validRef(ref_path)) return error.InvalidRef;
            if (repo.resolve(ref_path)) |_| {
                return error.RefAlreadyExists;
            } else |err| switch (err) {
                error.UnknownRef => {},
                else => return err,
            }
            break :blk .{ .new_branch = ref_path };
        }
        if (rev) |rev_name| {
            const ref_path = std.mem.print(&branch_buf, "refs/heads/{s}", .{rev_name}) catch break :blk .detached;
            if (Repo.validRef(ref_path)) {
                if (repo.resolve(ref_path)) |_| {
                    if (try isBranchCheckedOut(repo, ref_path)) return error.BranchAlreadyCheckedOut;
                    break :blk .{ .existing_branch = ref_path };
                } else |err| switch (err) {
                    error.UnknownRef => {},
                    else => return err,
                }
            }
        }
        break :blk .detached;
    };

    const base = pathBasename(path);
    if (base.len == 0 or base.len > 240 or !Repo.validPath(base) or std.ascii.eqlIgnoreCase(base, ".git")) {
        return error.InvalidPath;
    }

    try std.Io.Dir.cwd().createDirPath(repo.io, path);
    const target_dir = try std.Io.Dir.cwd().openDir(repo.io, path, .{ .iterate = true });
    defer target_dir.close(repo.io);

    {
        var check_iter = target_dir.iterate();
        if ((try check_iter.next(repo.io)) != null) return error.PathAlreadyExists;
    }

    var wt_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const abs_wt_len = try target_dir.realPath(repo.io, &wt_path_buf);
    const abs_wt_path = wt_path_buf[0..abs_wt_len];

    var common_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const abs_common_len = try repo.common.realPath(repo.io, &common_path_buf);
    const abs_common_path = common_path_buf[0..abs_common_len];

    repo.common.createDir(repo.io, "worktrees", .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    const worktrees_dir = try repo.common.openDir(repo.io, "worktrees", .{ .iterate = true, .follow_symlinks = false });
    defer worktrees_dir.close(repo.io);

    var id_buf: [256]u8 = undefined;
    var chosen_id: ?[]const u8 = null;
    for (0..max_worktrees + 1) |suffix| {
        const candidate = if (suffix == 0)
            base
        else
            std.mem.print(&id_buf, "{s}{d}", .{ base, suffix }) catch return error.InvalidPath;
        if (worktrees_dir.createDir(repo.io, candidate, .default_dir)) |_| {
            chosen_id = candidate;
            break;
        } else |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        }
    }
    const id = chosen_id orelse return error.TooManyWorktrees;

    var committed = false;
    var created_git_file = false;
    var created_branch_ref: ?[]const u8 = null;
    defer if (!committed) {
        if (created_branch_ref) |ref_path| {
            repo.deleteRef(ref_path) catch |err| std.log.err("cleanup worktree branch: {s}", .{@errorName(err)});
        }
        if (created_git_file) {
            target_dir.deleteFile(repo.io, ".git") catch |err| std.log.err("cleanup worktree .git: {s}", .{@errorName(err)});
        }
        deleteTreeIterative(repo.allocator, repo.io, worktrees_dir, id) catch |err| std.log.err("cleanup worktree metadata: {s}", .{@errorName(err)});
    };

    {
        const wt_meta = try worktrees_dir.openDir(repo.io, id, .{ .follow_symlinks = false });
        defer wt_meta.close(repo.io);

        try writeSmallFile(repo.io, wt_meta, "commondir", "../..\n", false);

        var gitdir_buf: [std.Io.Dir.max_path_bytes + 8]u8 = undefined;
        const gitdir_line = try std.mem.print(&gitdir_buf, "{s}/.git\n", .{abs_wt_path});
        try writeSmallFile(repo.io, wt_meta, "gitdir", gitdir_line, false);

        switch (head_mode) {
            .detached => {
                var oid_buf: [41]u8 = undefined;
                const oid_line = try std.mem.print(&oid_buf, "{s}\n", .{objects.formatOid(target_commit)});
                try writeSmallFile(repo.io, wt_meta, "HEAD", oid_line, false);
            },
            .new_branch => |ref_path| {
                var oid_buf: [41]u8 = undefined;
                const oid_line = try std.mem.print(&oid_buf, "{s}\n", .{objects.formatOid(target_commit)});
                try repo.write(ref_path, oid_line);
                created_branch_ref = ref_path;
                var head_buf: [4104]u8 = undefined;
                const head_line = try std.mem.print(&head_buf, "ref: {s}\n", .{ref_path});
                try writeSmallFile(repo.io, wt_meta, "HEAD", head_line, false);
            },
            .existing_branch => |ref_path| {
                var head_buf: [4104]u8 = undefined;
                const head_line = try std.mem.print(&head_buf, "ref: {s}\n", .{ref_path});
                try writeSmallFile(repo.io, wt_meta, "HEAD", head_line, false);
            },
        }
    }

    var pointer_buf: [std.Io.Dir.max_path_bytes + 300]u8 = undefined;
    const pointer_line = try std.mem.print(&pointer_buf, "gitdir: {s}/worktrees/{s}\n", .{ abs_common_path, id });
    try writeSmallFile(repo.io, target_dir, ".git", pointer_line, true);
    created_git_file = true;

    const wt_repo = try Repo.open(repo.allocator, repo.io, abs_wt_path);
    defer wt_repo.close();
    try mutate.resetWithReflinkSource(wt_repo, target_commit, true, false, repo);
    committed = true;
}

/// Removes the `locked` marker from the linked worktree matching `path`.
pub fn unlock(repo: Repo, path: []const u8) !void {
    if (path.len == 0 or path.len > std.Io.Dir.max_path_bytes) return error.InvalidPath;
    const worktrees_dir = repo.common.openDir(repo.io, "worktrees", .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return error.WorktreeNotFound,
        else => return err,
    };
    defer worktrees_dir.close(repo.io);

    var id_buf: [256]u8 = undefined;
    var wt_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const found = try findWorktreeId(repo, worktrees_dir, path, &id_buf, &wt_path_buf);

    const wt_meta = try worktrees_dir.openDir(repo.io, found.id, .{ .follow_symlinks = false });
    defer wt_meta.close(repo.io);

    wt_meta.deleteFile(repo.io, "locked") catch |err| switch (err) {
        error.FileNotFound => return error.WorktreeNotLocked,
        else => return err,
    };
}

/// Removes a linked worktree directory and its metadata without following symlinks.
/// Refuses to remove the main worktree or any locked worktree.
pub fn remove(repo: Repo, path: []const u8, force: bool) !void {
    if (path.len == 0 or path.len > std.Io.Dir.max_path_bytes) return error.InvalidPath;

    var main_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const main_path = try mainWorktreePath(repo, &main_buf);
    var abs_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const maybe_abs = try resolveExistingDirPath(repo.io, path, &abs_buf);
    const norm_path = trimTrailingSlashes(path);
    if ((if (maybe_abs) |abs| std.mem.eql(u8, abs, main_path) else false) or std.mem.eql(u8, norm_path, main_path)) {
        return error.CannotRemoveMainWorktree;
    }

    const worktrees_dir = repo.common.openDir(repo.io, "worktrees", .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return error.WorktreeNotFound,
        else => return err,
    };
    defer worktrees_dir.close(repo.io);

    var id_buf: [256]u8 = undefined;
    var wt_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const found = try findWorktreeId(repo, worktrees_dir, path, &id_buf, &wt_path_buf);

    {
        const wt_meta = try worktrees_dir.openDir(repo.io, found.id, .{ .follow_symlinks = false });
        defer wt_meta.close(repo.io);
        if (wt_meta.statFile(repo.io, "locked", .{ .follow_symlinks = false })) |_| {
            return error.WorktreeLocked;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
    }

    if (!force) {
        if (try isWorktreeDirty(repo, found.wt_path)) return error.DirtyWorktree;
    }

    try deleteAbsoluteTree(repo.allocator, repo.io, found.wt_path);
    try deleteTreeIterative(repo.allocator, repo.io, worktrees_dir, found.id);
}

/// Removes stale unlocked `.git/worktrees/*` entries whose worktree directories no longer exist.
pub fn prune(repo: Repo) !void {
    const worktrees_dir = repo.common.openDir(repo.io, "worktrees", .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer worktrees_dir.close(repo.io);

    const ids = try collectWorktreeIds(repo.allocator, repo.io, worktrees_dir);
    defer freeWorktreeIds(repo.allocator, ids);

    for (ids) |id| {
        const should_prune = blk: {
            const wt_meta = worktrees_dir.openDir(repo.io, id, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound, error.NotDir => break :blk false,
                else => return err,
            };
            defer wt_meta.close(repo.io);

            if (wt_meta.statFile(repo.io, "locked", .{ .follow_symlinks = false })) |_| {
                break :blk false;
            } else |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            }

            const gitdir_raw = wt_meta.readFileAlloc(repo.io, "gitdir", repo.allocator, .limited(max_meta_file_bytes)) catch |err| switch (err) {
                error.FileNotFound => break :blk true,
                else => return err,
            };
            defer repo.allocator.free(gitdir_raw);

            const gitdir_trimmed = std.mem.trimEnd(u8, gitdir_raw, "\r\n");
            const wt_path = stripGitSuffix(gitdir_trimmed);

            const exists = if (std.Io.Dir.cwd().openDir(repo.io, wt_path, .{})) |d| open_blk: {
                d.close(repo.io);
                break :open_blk true;
            } else |err| switch (err) {
                error.FileNotFound, error.NotDir => false,
                else => return err,
            };
            break :blk !exists;
        };

        if (should_prune) {
            try deleteTreeIterative(repo.allocator, repo.io, worktrees_dir, id);
        }
    }
}

fn createTestRepo(allocator: std.mem.Allocator, io: std.Io, base_dir: std.Io.Dir) !struct {
    repo: Repo,
    commit1: objects.Oid,
    commit2: objects.Oid,
    main_path: []u8,
} {
    try base_dir.createDir(io, "main", .default_dir);
    const main_dir = try base_dir.openDir(io, "main", .{ .iterate = true });
    defer main_dir.close(io);
    try main_dir.createDir(io, ".git", .default_dir);
    const git = try main_dir.openDir(io, ".git", .{});
    defer git.close(io);
    try writeSmallFile(io, git, "HEAD", "ref: refs/heads/main\n", false);

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const main_len = try main_dir.realPath(io, &path_buf);
    const main_path = try allocator.dupe(u8, path_buf[0..main_len]);
    errdefer allocator.free(main_path);

    const repo = try Repo.open(allocator, io, main_path);
    errdefer repo.close();

    const blob1 = try repo.storeObject(.blob, "hello worktree\n");
    var tree1_buf: [64]u8 = undefined;
    const tree1_hdr = try std.mem.print(&tree1_buf, "100644 a.txt\x00", .{});
    @memcpy(tree1_buf[tree1_hdr.len..][0..20], &blob1);
    const tree1 = try repo.storeObject(.tree, tree1_buf[0 .. tree1_hdr.len + 20]);

    var c1_buf: [256]u8 = undefined;
    const c1_data = try std.mem.print(
        &c1_buf,
        "tree {s}\nauthor T <t@e> 100 +0000\ncommitter T <t@e> 100 +0000\n\nc1\n",
        .{objects.formatOid(tree1)},
    );
    const c1 = try repo.storeObject(.commit, c1_data);

    const blob2 = try repo.storeObject(.blob, "second commit\n");
    var tree2_buf: [64]u8 = undefined;
    const tree2_hdr = try std.mem.print(&tree2_buf, "100644 a.txt\x00", .{});
    @memcpy(tree2_buf[tree2_hdr.len..][0..20], &blob2);
    const tree2 = try repo.storeObject(.tree, tree2_buf[0 .. tree2_hdr.len + 20]);

    var c2_buf: [320]u8 = undefined;
    const c2_data = try std.mem.print(
        &c2_buf,
        "tree {s}\nparent {s}\nauthor T <t@e> 200 +0000\ncommitter T <t@e> 200 +0000\n\nc2\n",
        .{ objects.formatOid(tree2), objects.formatOid(c1) },
    );
    const c2 = try repo.storeObject(.commit, c2_data);

    var oid_buf: [41]u8 = undefined;
    try repo.write("refs/heads/main", try std.mem.print(&oid_buf, "{s}\n", .{objects.formatOid(c1)}));
    try repo.write("refs/heads/topic", try std.mem.print(&oid_buf, "{s}\n", .{objects.formatOid(c2)}));
    try repo.write("HEAD", "ref: refs/heads/main\n");

    return .{
        .repo = repo,
        .commit1 = c1,
        .commit2 = c2,
        .main_path = main_path,
    };
}

test "worktree add --detach, add -b, listPorcelain, unlock, remove, and prune" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root_path = root_buf[0..root_len];

    const setup = try createTestRepo(allocator, io, tmp.dir);
    defer allocator.free(setup.main_path);
    defer setup.repo.close();
    const repo = setup.repo;

    var wt_detach_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const wt_detach_path = try std.mem.print(&wt_detach_buf, "{s}/wt-detach", .{root_path});

    var wt_branch_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const wt_branch_path = try std.mem.print(&wt_branch_buf, "{s}/wt-branch", .{root_path});

    var wt_topic_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const wt_topic_path = try std.mem.print(&wt_topic_buf, "{s}/wt-topic", .{root_path});

    // 1. Add detached worktree at HEAD (commit1) and verify checked-out content.
    try add(repo, wt_detach_path, "HEAD", .{ .detach = true, .quiet = true });
    {
        const wt_dir = try std.Io.Dir.cwd().openDir(io, wt_detach_path, .{});
        defer wt_dir.close(io);
        const content = try wt_dir.readFileAlloc(io, "a.txt", allocator, .limited(1024));
        defer allocator.free(content);
        try std.testing.expectEqualStrings("hello worktree\n", content);
    }

    // 2. Add new branch worktree at topic (commit2); duplicate branch is refused.
    try add(repo, wt_branch_path, "topic", .{ .new_branch = "feat-1" });
    try std.testing.expectError(error.RefAlreadyExists, add(repo, wt_topic_path, "HEAD", .{ .new_branch = "feat-1" }));
    {
        const wt_dir = try std.Io.Dir.cwd().openDir(io, wt_branch_path, .{});
        defer wt_dir.close(io);
        const content = try wt_dir.readFileAlloc(io, "a.txt", allocator, .limited(1024));
        defer allocator.free(content);
        try std.testing.expectEqualStrings("second commit\n", content);
    }

    // 3. Refusing already checked-out local branch (main and feat-1).
    try std.testing.expectError(error.BranchAlreadyCheckedOut, add(repo, wt_topic_path, "main", .{}));
    try std.testing.expectError(error.BranchAlreadyCheckedOut, add(repo, wt_topic_path, "feat-1", .{}));

    // 4. Lock wt-branch with a reason and verify listPorcelain byte-for-byte from main and linked worktree.
    {
        const lock_file = try repo.common.createFile(io, "worktrees/wt-branch/locked", .{});
        defer lock_file.close(io);
        try lock_file.writeStreamingAll(io, "busy run\n");
    }

    var expected_list: std.Io.Writer.Allocating = .init(allocator);
    defer expected_list.deinit();
    try expected_list.writer.print(
        "worktree {s}\nHEAD {s}\nbranch refs/heads/main\n\n" ++
            "worktree {s}\nHEAD {s}\nbranch refs/heads/feat-1\nlocked busy run\n\n" ++
            "worktree {s}\nHEAD {s}\ndetached\n\n",
        .{
            setup.main_path,
            objects.formatOid(setup.commit1),
            wt_branch_path,
            objects.formatOid(setup.commit2),
            wt_detach_path,
            objects.formatOid(setup.commit1),
        },
    );

    var out_main: std.Io.Writer.Allocating = .init(allocator);
    defer out_main.deinit();
    try listPorcelain(repo, &out_main.writer);
    try std.testing.expectEqualStrings(expected_list.written(), out_main.written());

    {
        const linked_repo = try Repo.open(allocator, io, wt_detach_path);
        defer linked_repo.close();
        var out_linked: std.Io.Writer.Allocating = .init(allocator);
        defer out_linked.deinit();
        try listPorcelain(linked_repo, &out_linked.writer);
        try std.testing.expectEqualStrings(expected_list.written(), out_linked.written());
    }

    // 5. Removing main worktree or locked worktree is refused.
    try std.testing.expectError(error.CannotRemoveMainWorktree, remove(repo, setup.main_path, true));
    try std.testing.expectError(error.WorktreeLocked, remove(repo, wt_branch_path, true));

    // 6. Unlock wt-branch; unlocking again fails with WorktreeNotLocked.
    try unlock(repo, wt_branch_path);
    try std.testing.expectError(error.WorktreeNotLocked, unlock(repo, wt_branch_path));

    // 7. Dirty worktree is refused without force, and removed with force without following symlinks.
    var outside_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const outside_path = try std.mem.print(&outside_buf, "{s}/outside-keep", .{root_path});
    try tmp.dir.createDir(io, "outside-keep", .default_dir);
    {
        const keep_dir = try tmp.dir.openDir(io, "outside-keep", .{});
        defer keep_dir.close(io);
        try writeSmallFile(io, keep_dir, "sentinel.txt", "keep me\n", false);
    }
    {
        const wt_dir = try std.Io.Dir.cwd().openDir(io, wt_branch_path, .{});
        defer wt_dir.close(io);
        try wt_dir.symLink(io, outside_path, "escape-link", .{});
        try writeSmallFile(io, wt_dir, "untracked.txt", "dirty\n", false);
    }
    try std.testing.expectError(error.DirtyWorktree, remove(repo, wt_branch_path, false));
    try remove(repo, wt_branch_path, true);

    // Verify outside symlink target is completely untouched!
    {
        const keep_dir = try tmp.dir.openDir(io, "outside-keep", .{});
        defer keep_dir.close(io);
        const sentinel = try keep_dir.readFileAlloc(io, "sentinel.txt", allocator, .limited(64));
        defer allocator.free(sentinel);
        try std.testing.expectEqualStrings("keep me\n", sentinel);
    }

    // 8. Delete wt-detach directory manually, verify listPorcelain reports prunable, then prune!
    try deleteAbsoluteTree(allocator, io, wt_detach_path);
    {
        var out_prunable: std.Io.Writer.Allocating = .init(allocator);
        defer out_prunable.deinit();
        try listPorcelain(repo, &out_prunable.writer);
        try std.testing.expect(std.mem.find(u8, out_prunable.written(), "prunable gitdir file points to non-existent location\n") != null);
    }

    try prune(repo);

    // After prune, only main worktree remains.
    var out_final: std.Io.Writer.Allocating = .init(allocator);
    defer out_final.deinit();
    try listPorcelain(repo, &out_final.writer);
    var expected_final: std.Io.Writer.Allocating = .init(allocator);
    defer expected_final.deinit();
    try expected_final.writer.print("worktree {s}\nHEAD {s}\nbranch refs/heads/main\n\n", .{
        setup.main_path,
        objects.formatOid(setup.commit1),
    });
    try std.testing.expectEqualStrings(expected_final.written(), out_final.written());
}

test "worktree existing branch, basename collision, clean remove, and locked prune preservation" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root_path = root_buf[0..root_len];

    const setup = try createTestRepo(allocator, io, tmp.dir);
    defer allocator.free(setup.main_path);
    defer setup.repo.close();
    const repo = setup.repo;

    // 1. Checkout existing local branch `topic` (not checked out anywhere).
    var wt1_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const wt1_path = try std.mem.print(&wt1_buf, "{s}/a/shared", .{root_path});
    try add(repo, wt1_path, "topic", .{});

    // 2. Duplicate basename `shared` in a different parent directory gets id `shared1`.
    var wt2_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const wt2_path = try std.mem.print(&wt2_buf, "{s}/b/shared", .{root_path});
    try add(repo, wt2_path, "HEAD", .{ .detach = true });

    // Verify both metadata directories exist (`shared` and `shared1`).
    _ = try repo.common.statFile(io, "worktrees/shared/HEAD", .{});
    _ = try repo.common.statFile(io, "worktrees/shared1/HEAD", .{});

    // 3. Clean worktree can be removed with force=false.
    try remove(repo, wt1_path, false);

    // 4. Lock `shared1` (empty lock file), delete its directory, verify listPorcelain prints `locked`
    //    without `prunable`, and verify `prune` preserves it until unlocked.
    {
        const lock_file = try repo.common.createFile(io, "worktrees/shared1/locked", .{});
        lock_file.close(io);
    }
    try deleteAbsoluteTree(allocator, io, wt2_path);

    {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try listPorcelain(repo, &out.writer);
        try std.testing.expect(std.mem.find(u8, out.written(), "locked\n") != null);
        try std.testing.expect(std.mem.find(u8, out.written(), "prunable") == null);
    }

    try prune(repo);
    _ = try repo.common.statFile(io, "worktrees/shared1/HEAD", .{});

    // Unlock by id basename, then prune removes it.
    try unlock(repo, "shared1");
    try prune(repo);
    try std.testing.expectError(error.FileNotFound, repo.common.statFile(io, "worktrees/shared1/HEAD", .{}));
}
