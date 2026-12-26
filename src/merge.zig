// SPDX-License-Identifier: GPL-3.0-only
//! Bounded 3-way line/tree merge, conflict recording, cherry-pick, and linear rebase replay.
const std = @import("std");
const Repo = @import("Repo.zig");
const config = @import("config.zig");
const diff = @import("diff.zig");
const graph = @import("graph.zig");
const mutate = @import("mutate.zig");
const objects = @import("objects.zig");
const sparse = @import("sparse.zig");
const stage = @import("stage.zig");
const worktree = @import("worktree.zig");

const max_tree_depth: usize = 256;
const max_replay_commits: usize = 10_000;
const max_delete_entries: usize = 4096;

pub const MergeFileResult = struct {
    data: []u8,
    conflicts: usize,
};

pub const MergeMode = enum {
    normal,
    ff_only,
    no_ff,
    squash,
};

pub const MergeOutcome = enum {
    up_to_date,
    fast_forward,
    merged,
    squashed,
    conflicted,
};

const ChangeHunk = struct {
    base_start: usize,
    base_end: usize,
    side_start: usize,
    side_end: usize,
};

fn oidEqual(a: objects.Oid, b: objects.Oid) bool {
    return std.mem.eql(u8, &a, &b);
}

fn entrySame(a: ?worktree.Entry, b: ?worktree.Entry) bool {
    const ea = a orelse return b == null;
    const eb = b orelse return false;
    return ea.mode == eb.mode and oidEqual(ea.oid, eb.oid);
}

fn isRegularFileMode(mode: u32) bool {
    return mode == 0o100644 or mode == 0o100755;
}

/// Converts a Myers edit script into strictly ordered, non-overlapping base-relative hunks.
/// Caller frees the returned slice with `allocator`.
fn buildHunks(allocator: std.mem.Allocator, ops: []const diff.EditOp) ![]ChangeHunk {
    var hunks: std.ArrayList(ChangeHunk) = .empty;
    errdefer hunks.deinit(allocator);

    var bi: usize = 0;
    var si: usize = 0;
    var idx: usize = 0;
    while (idx < ops.len) {
        if (ops[idx] == .equal) {
            bi += 1;
            si += 1;
            idx += 1;
            continue;
        }
        const base_start = bi;
        const side_start = si;
        while (idx < ops.len and ops[idx] != .equal) {
            switch (ops[idx]) {
                .delete => bi += 1,
                .insert => si += 1,
                .equal => break,
            }
            idx += 1;
        }
        if (hunks.items.len >= diff.max_diff_lines) return error.DiffTooLarge;
        try hunks.append(allocator, .{
            .base_start = base_start,
            .base_end = bi,
            .side_start = side_start,
            .side_end = si,
        });
    }
    return hunks.toOwnedSlice(allocator);
}

fn hunksOverlap(a: ChangeHunk, b: ChangeHunk) bool {
    const a_ins = a.base_start == a.base_end;
    const b_ins = b.base_start == b.base_end;
    if (a_ins and b_ins) return a.base_start == b.base_start;
    if (a_ins) return b.base_start <= a.base_start and a.base_start <= b.base_end;
    if (b_ins) return a.base_start <= b.base_start and b.base_start <= a.base_end;
    return a.base_start < b.base_end and b.base_start < a.base_end;
}

fn hunkOverlapsRange(h: ChangeHunk, start: usize, end: usize) bool {
    if (h.base_start == h.base_end) {
        return start <= h.base_start and h.base_start <= end;
    }
    if (start == end) {
        return h.base_start <= start and start <= h.base_end;
    }
    return h.base_start < end and start < h.base_end;
}

fn renderSideCluster(
    writer: *std.Io.Writer,
    base_lines: []const []const u8,
    side_lines: []const []const u8,
    hunks: []const ChangeHunk,
    cluster_start: usize,
    cluster_end: usize,
) !void {
    var cur = cluster_start;
    for (hunks) |h| {
        if (h.base_start > cur) {
            for (base_lines[cur..h.base_start]) |line| try writer.writeAll(line);
        }
        for (side_lines[h.side_start..h.side_end]) |line| try writer.writeAll(line);
        cur = h.base_end;
    }
    if (cluster_end > cur) {
        for (base_lines[cur..cluster_end]) |line| try writer.writeAll(line);
    }
}

/// Performs an iterative 3-way line merge of `ours` and `theirs` relative to `base`.
/// Caller frees `result.data` with `allocator`.
pub fn mergeLines(
    allocator: std.mem.Allocator,
    base: []const u8,
    ours: []const u8,
    theirs: []const u8,
    ours_label: []const u8,
    theirs_label: []const u8,
) !MergeFileResult {
    if (base.len > objects.max_object_bytes or ours.len > objects.max_object_bytes or theirs.len > objects.max_object_bytes) {
        return error.ObjectTooLarge;
    }
    if (std.mem.eql(u8, ours, theirs)) {
        return .{ .data = try allocator.dupe(u8, ours), .conflicts = 0 };
    }
    if (std.mem.eql(u8, ours, base)) {
        return .{ .data = try allocator.dupe(u8, theirs), .conflicts = 0 };
    }
    if (std.mem.eql(u8, theirs, base)) {
        return .{ .data = try allocator.dupe(u8, ours), .conflicts = 0 };
    }

    const base_lines = try diff.splitLines(allocator, base);
    defer allocator.free(base_lines);
    const ours_lines = try diff.splitLines(allocator, ours);
    defer allocator.free(ours_lines);
    const theirs_lines = try diff.splitLines(allocator, theirs);
    defer allocator.free(theirs_lines);

    var ours_diff = try diff.diffLines(allocator, base_lines, ours_lines);
    defer ours_diff.deinit(allocator);
    var theirs_diff = try diff.diffLines(allocator, base_lines, theirs_lines);
    defer theirs_diff.deinit(allocator);

    const ours_hunks = try buildHunks(allocator, ours_diff.ops);
    defer allocator.free(ours_hunks);
    const theirs_hunks = try buildHunks(allocator, theirs_diff.ops);
    defer allocator.free(theirs_hunks);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    var ours_chunk: std.Io.Writer.Allocating = .init(allocator);
    defer ours_chunk.deinit();
    var theirs_chunk: std.Io.Writer.Allocating = .init(allocator);
    defer theirs_chunk.deinit();

    var base_pos: usize = 0;
    var oi: usize = 0;
    var ti: usize = 0;
    var conflicts: usize = 0;

    while (oi < ours_hunks.len or ti < theirs_hunks.len) {
        if (oi < ours_hunks.len and ti < theirs_hunks.len and hunksOverlap(ours_hunks[oi], theirs_hunks[ti])) {
            const o_start = oi;
            const t_start = ti;
            const cluster_start = @min(ours_hunks[oi].base_start, theirs_hunks[ti].base_start);
            var cluster_end = @max(ours_hunks[oi].base_end, theirs_hunks[ti].base_end);
            oi += 1;
            ti += 1;

            const max_steps = try std.math.add(usize, ours_hunks.len - oi, theirs_hunks.len - ti);
            for (0..max_steps + 1) |_| {
                var extended = false;
                if (oi < ours_hunks.len and hunkOverlapsRange(ours_hunks[oi], cluster_start, cluster_end)) {
                    cluster_end = @max(cluster_end, ours_hunks[oi].base_end);
                    oi += 1;
                    extended = true;
                }
                if (ti < theirs_hunks.len and hunkOverlapsRange(theirs_hunks[ti], cluster_start, cluster_end)) {
                    cluster_end = @max(cluster_end, theirs_hunks[ti].base_end);
                    ti += 1;
                    extended = true;
                }
                if (!extended) break;
            }

            if (cluster_start > base_pos) {
                for (base_lines[base_pos..cluster_start]) |line| try out.writer.writeAll(line);
            }

            ours_chunk.clearRetainingCapacity();
            theirs_chunk.clearRetainingCapacity();
            try renderSideCluster(&ours_chunk.writer, base_lines, ours_lines, ours_hunks[o_start..oi], cluster_start, cluster_end);
            try renderSideCluster(&theirs_chunk.writer, base_lines, theirs_lines, theirs_hunks[t_start..ti], cluster_start, cluster_end);

            const o_bytes = ours_chunk.written();
            const t_bytes = theirs_chunk.written();
            if (std.mem.eql(u8, o_bytes, t_bytes)) {
                try out.writer.writeAll(o_bytes);
            } else {
                conflicts = try std.math.add(usize, conflicts, 1);
                try out.writer.print("<<<<<<< {s}\n", .{ours_label});
                try out.writer.writeAll(o_bytes);
                if (o_bytes.len > 0 and o_bytes[o_bytes.len - 1] != '\n') {
                    try out.writer.writeByte('\n');
                }
                try out.writer.writeAll("=======\n");
                try out.writer.writeAll(t_bytes);
                if (t_bytes.len > 0 and t_bytes[t_bytes.len - 1] != '\n') {
                    try out.writer.writeByte('\n');
                }
                try out.writer.print(">>>>>>> {s}\n", .{theirs_label});
            }
            base_pos = cluster_end;
        } else if (ti >= theirs_hunks.len or (oi < ours_hunks.len and ours_hunks[oi].base_start <= theirs_hunks[ti].base_start)) {
            const h = ours_hunks[oi];
            oi += 1;
            if (h.base_start > base_pos) {
                for (base_lines[base_pos..h.base_start]) |line| try out.writer.writeAll(line);
            }
            for (ours_lines[h.side_start..h.side_end]) |line| try out.writer.writeAll(line);
            base_pos = h.base_end;
        } else {
            const h = theirs_hunks[ti];
            ti += 1;
            if (h.base_start > base_pos) {
                for (base_lines[base_pos..h.base_start]) |line| try out.writer.writeAll(line);
            }
            for (theirs_lines[h.side_start..h.side_end]) |line| try out.writer.writeAll(line);
            base_pos = h.base_end;
        }
        if (out.written().len > objects.max_object_bytes) return error.ObjectTooLarge;
    }

    if (base_pos < base_lines.len) {
        for (base_lines[base_pos..]) |line| try out.writer.writeAll(line);
    }
    if (out.written().len > objects.max_object_bytes) return error.ObjectTooLarge;

    const merged_bytes = try out.toOwnedSlice();
    return .{ .data = merged_bytes, .conflicts = conflicts };
}

fn loadBlob(repo: Repo, oid: objects.Oid) ![]u8 {
    const obj = try repo.object(oid);
    errdefer repo.allocator.free(obj.data);
    if (obj.kind != .blob) return error.InvalidTree;
    return obj.data;
}

fn pruneEmptyParents(repo: Repo, path: []const u8) void {
    var current = path;
    for (0..max_tree_depth) |_| {
        const slash = std.mem.findScalarLast(u8, current, '/') orelse return;
        current = current[0..slash];
        const p = worktree.parent(repo, current, false) catch return;
        defer p.dir.close(repo.io);
        p.dir.deleteDir(repo.io, p.name) catch return;
    }
}

fn removeWorktreeFile(repo: Repo, path: []const u8) !void {
    const p = worktree.parent(repo, path, false) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return,
        else => return err,
    };
    defer p.dir.close(repo.io);
    p.dir.deleteFile(repo.io, p.name) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    pruneEmptyParents(repo, path);
}

fn writeIndexLocked(repo: Repo, entries: []const worktree.Entry) !void {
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

const PendingInstall = struct {
    entry: worktree.Entry,
    data: []u8,
};

fn appendEntry(repo: Repo, list: *std.ArrayList(worktree.Entry), path: []const u8, oid: objects.Oid, mode: u32, entry_stage: u2) !void {
    if (list.items.len >= worktree.max_entries) return error.TooManyFiles;
    try list.ensureUnusedCapacity(repo.allocator, 1);
    const path_copy = try repo.allocator.dupe(u8, path);
    list.appendAssumeCapacity(.{
        .path = path_copy,
        .oid = oid,
        .mode = mode,
        .stage = entry_stage,
    });
}

fn minPathOf(a: ?[]const u8, b: ?[]const u8, c: ?[]const u8) ?[]const u8 {
    var best: ?[]const u8 = null;
    for ([_]?[]const u8{ a, b, c }) |cand| {
        const p = cand orelse continue;
        if (best) |cur| {
            if (std.mem.order(u8, p, cur) == .lt) best = p;
        } else {
            best = p;
        }
    }
    return best;
}

fn pickMergedMode(base_entry: ?worktree.Entry, ours_entry: worktree.Entry, theirs_entry: worktree.Entry) u32 {
    if (ours_entry.mode == theirs_entry.mode) return ours_entry.mode;
    if (base_entry) |b| {
        if (ours_entry.mode == b.mode) return theirs_entry.mode;
        if (theirs_entry.mode == b.mode) return ours_entry.mode;
    }
    return ours_entry.mode;
}

/// Performs a 3-way sorted tree merge, updating the worktree and `.git/index`.
/// Returns the number of conflicted paths.
fn mergeTrees(
    repo: Repo,
    base_entries: []const worktree.Entry,
    ours_entries: []const worktree.Entry,
    theirs_entries: []const worktree.Entry,
    ours_label: []const u8,
    theirs_label: []const u8,
) !usize {
    var new_index: std.ArrayList(worktree.Entry) = .empty;
    defer {
        for (new_index.items) |entry| repo.allocator.free(entry.path);
        new_index.deinit(repo.allocator);
    }

    var pending_deletes: std.ArrayList([]const u8) = .empty;
    defer pending_deletes.deinit(repo.allocator);

    var pending_installs: std.ArrayList(PendingInstall) = .empty;
    defer {
        for (pending_installs.items) |item| repo.allocator.free(item.data);
        pending_installs.deinit(repo.allocator);
    }

    var bi: usize = 0;
    var oi: usize = 0;
    var ti: usize = 0;
    var total_conflicts: usize = 0;

    while (bi < base_entries.len or oi < ours_entries.len or ti < theirs_entries.len) {
        const b_path: ?[]const u8 = if (bi < base_entries.len) base_entries[bi].path else null;
        const o_path: ?[]const u8 = if (oi < ours_entries.len) ours_entries[oi].path else null;
        const t_path: ?[]const u8 = if (ti < theirs_entries.len) theirs_entries[ti].path else null;
        const path = minPathOf(b_path, o_path, t_path) orelse break;

        if (!worktree.validPath(path)) return error.UnsafeTreePath;

        var b: ?worktree.Entry = null;
        if (bi < base_entries.len and std.mem.eql(u8, base_entries[bi].path, path)) {
            b = base_entries[bi];
            bi += 1;
        }
        var o: ?worktree.Entry = null;
        if (oi < ours_entries.len and std.mem.eql(u8, ours_entries[oi].path, path)) {
            o = ours_entries[oi];
            oi += 1;
        }
        var t: ?worktree.Entry = null;
        if (ti < theirs_entries.len and std.mem.eql(u8, theirs_entries[ti].path, path)) {
            t = theirs_entries[ti];
            ti += 1;
        }

        // Case 1: Both sides agree (unchanged, identical edit, or both deleted).
        if (entrySame(o, t)) {
            if (o) |oe| {
                try appendEntry(repo, &new_index, path, oe.oid, oe.mode, 0);
            }
            continue;
        }

        // Case 2: Ours unchanged from base -> take theirs.
        if (entrySame(o, b)) {
            if (t) |te| {
                if (pending_installs.items.len >= worktree.max_entries) return error.TooManyFiles;
                const data = try loadBlob(repo, te.oid);
                errdefer repo.allocator.free(data);
                try pending_installs.ensureUnusedCapacity(repo.allocator, 1);
                try appendEntry(repo, &new_index, path, te.oid, te.mode, 0);
                pending_installs.appendAssumeCapacity(.{ .entry = te, .data = data });
            } else {
                if (pending_deletes.items.len >= worktree.max_entries) return error.TooManyFiles;
                try pending_deletes.append(repo.allocator, path);
            }
            continue;
        }

        // Case 3: Theirs unchanged from base -> keep ours.
        if (entrySame(t, b)) {
            if (o) |oe| {
                try appendEntry(repo, &new_index, path, oe.oid, oe.mode, 0);
            }
            continue;
        }

        // Case 4: Both sides diverged from base and from each other.
        if (o != null and t != null) {
            const oe = o orelse return error.InvalidTree;
            const te = t orelse return error.InvalidTree;
            const can_text_merge = isRegularFileMode(oe.mode) and isRegularFileMode(te.mode) and
                (b == null or isRegularFileMode((b orelse oe).mode));

            if (can_text_merge) {
                const base_owned: ?[]u8 = if (b) |be| try loadBlob(repo, be.oid) else null;
                defer if (base_owned) |bytes| repo.allocator.free(bytes);
                const base_bytes: []const u8 = base_owned orelse "";

                const ours_bytes = try loadBlob(repo, oe.oid);
                defer repo.allocator.free(ours_bytes);
                const theirs_bytes = try loadBlob(repo, te.oid);
                defer repo.allocator.free(theirs_bytes);

                const is_bin = diff.isBinary(base_bytes) or diff.isBinary(ours_bytes) or diff.isBinary(theirs_bytes);
                if (!is_bin and b != null) {
                    const merged = try mergeLines(repo.allocator, base_bytes, ours_bytes, theirs_bytes, ours_label, theirs_label);
                    errdefer repo.allocator.free(merged.data);

                    const merged_mode = pickMergedMode(b, oe, te);
                    if (merged.conflicts == 0) {
                        if (pending_installs.items.len >= worktree.max_entries) return error.TooManyFiles;
                        const merged_oid = try repo.storeObject(.blob, merged.data);
                        const merged_entry: worktree.Entry = .{
                            .path = path,
                            .oid = merged_oid,
                            .mode = merged_mode,
                        };
                        try pending_installs.ensureUnusedCapacity(repo.allocator, 1);
                        try appendEntry(repo, &new_index, path, merged_oid, merged_mode, 0);
                        pending_installs.appendAssumeCapacity(.{ .entry = merged_entry, .data = merged.data });
                        continue;
                    }

                    // Text conflict: write conflict markers to worktree and record stages 1/2/3.
                    if (pending_installs.items.len >= worktree.max_entries) return error.TooManyFiles;
                    total_conflicts = try std.math.add(usize, total_conflicts, 1);
                    const work_entry: worktree.Entry = .{
                        .path = path,
                        .oid = oe.oid,
                        .mode = merged_mode,
                    };
                    try pending_installs.ensureUnusedCapacity(repo.allocator, 1);
                    if (b) |be| try appendEntry(repo, &new_index, path, be.oid, be.mode, 1);
                    try appendEntry(repo, &new_index, path, oe.oid, oe.mode, 2);
                    try appendEntry(repo, &new_index, path, te.oid, te.mode, 3);
                    pending_installs.appendAssumeCapacity(.{ .entry = work_entry, .data = merged.data });
                    continue;
                }

                // Add/add text conflict: emit conflict markers in worktree and record stages 2/3.
                if (!is_bin and b == null) {
                    if (pending_installs.items.len >= worktree.max_entries) return error.TooManyFiles;
                    const merged = try mergeLines(repo.allocator, "", ours_bytes, theirs_bytes, ours_label, theirs_label);
                    errdefer repo.allocator.free(merged.data);

                    total_conflicts = try std.math.add(usize, total_conflicts, 1);
                    const work_entry: worktree.Entry = .{
                        .path = path,
                        .oid = oe.oid,
                        .mode = oe.mode,
                    };
                    try pending_installs.ensureUnusedCapacity(repo.allocator, 1);
                    try appendEntry(repo, &new_index, path, oe.oid, oe.mode, 2);
                    try appendEntry(repo, &new_index, path, te.oid, te.mode, 3);
                    pending_installs.appendAssumeCapacity(.{ .entry = work_entry, .data = merged.data });
                    continue;
                }
            }

            // Binary or symlink conflict: keep ours in worktree and record stages 1/2/3.
            total_conflicts = try std.math.add(usize, total_conflicts, 1);
            if (b) |be| try appendEntry(repo, &new_index, path, be.oid, be.mode, 1);
            try appendEntry(repo, &new_index, path, oe.oid, oe.mode, 2);
            try appendEntry(repo, &new_index, path, te.oid, te.mode, 3);
            continue;
        }

        // Modify/delete conflict: one of `o` or `t` is null.
        total_conflicts = try std.math.add(usize, total_conflicts, 1);
        if (b) |be| try appendEntry(repo, &new_index, path, be.oid, be.mode, 1);
        if (o) |oe| {
            try appendEntry(repo, &new_index, path, oe.oid, oe.mode, 2);
        } else if (t) |te| {
            if (pending_installs.items.len >= worktree.max_entries) return error.TooManyFiles;
            const data = try loadBlob(repo, te.oid);
            errdefer repo.allocator.free(data);
            try pending_installs.ensureUnusedCapacity(repo.allocator, 1);
            try appendEntry(repo, &new_index, path, te.oid, te.mode, 3);
            pending_installs.appendAssumeCapacity(.{ .entry = te, .data = data });
        }
    }

    const old = try worktree.indexWithMeta(repo);
    defer worktree.free(repo, old.entries);
    // Everything below overwrites: a staged change, or an edit in a file that the merge touches, must stop it.
    if (old.entries.len != ours_entries.len) return error.WorktreeConflict;
    for (old.entries, ours_entries) |entry, committed| {
        if (entry.stage != 0 or !std.mem.eql(u8, entry.path, committed.path) or !entry.sameContent(committed)) return error.WorktreeConflict;
    }
    const is_sparse = try sparse.carryOver(repo, new_index.items, old.entries);
    var dir_cache = worktree.DirCache.init(repo);
    defer dir_cache.deinit();
    for (pending_deletes.items) |path| {
        try requireUnedited(repo, &dir_cache, old, path);
    }
    for (pending_installs.items) |item| {
        try requireUnedited(repo, &dir_cache, old, item.entry.path);
    }

    for (pending_deletes.items) |path| {
        try removeWorktreeFile(repo, path);
    }
    dir_cache.clear();
    for (pending_installs.items) |item| {
        // Null for a conflict: its file goes to the worktree even outside the sparse checkout, without stat data.
        const merged = findMerged(new_index.items, item.entry.path);
        if (merged) |entry| {
            if (is_sparse and entry.skipWorktree()) continue;
        }
        try worktree.install(repo, item.entry, item.data);
        if (merged) |entry| try worktree.recordStat(repo, &dir_cache, entry);
    }

    try writeIndexLocked(repo, new_index.items);
    return total_conflicts;
}

fn comparePathToEntry(key: []const u8, entry: worktree.Entry) std.math.Order {
    return std.mem.order(u8, key, entry.path);
}

fn findMerged(sorted_entries: []worktree.Entry, path: []const u8) ?*worktree.Entry {
    const found = std.sort.binarySearch(worktree.Entry, sorted_entries, path, comparePathToEntry) orelse return null;
    return if (sorted_entries[found].stage == 0) &sorted_entries[found] else null;
}

/// Fails when the file at `path` has content that the index does not. A missing file loses nothing.
fn requireUnedited(repo: Repo, dir_cache: *worktree.DirCache, old: worktree.IndexData, path: []const u8) !void {
    const found = std.sort.binarySearch(worktree.Entry, old.entries, path, comparePathToEntry) orelse {
        const untracked = try worktree.inspectFile(repo, dir_cache, .{ .path = path, .oid = @splat(0), .mode = 0 }, null);
        if (untracked.oid != null) return error.UntrackedConflict;
        return;
    };
    const inspected = try worktree.inspectFile(repo, dir_cache, old.entries[found], old.mtime_ns);
    const actual = inspected.oid orelse return;
    if (!oidEqual(actual, old.entries[found].oid)) return error.WorktreeConflict;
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
    message: []const u8,
) !void {
    const existing = repo.read("logs/HEAD") catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    defer if (existing) |bytes| repo.allocator.free(bytes);

    var output: std.Io.Writer.Allocating = .init(repo.allocator);
    defer output.deinit();
    if (existing) |bytes| try output.writer.writeAll(bytes);
    try output.writer.print("{s} {s} {s} <{s}> {d} +0000\t{s}\n", .{
        objects.formatOid(previous),
        objects.formatOid(current),
        user_name,
        user_email,
        timestamp,
        message,
    });
    if (output.written().len > Repo.max_file_bytes) return error.ReflogTooLarge;
    try repo.write("logs/HEAD", output.written());
}

fn createMergeCommit(
    repo: Repo,
    first_parent: objects.Oid,
    second_parent: objects.Oid,
    message: []const u8,
) !objects.Oid {
    const tree_oid = try stage.writeTree(repo);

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
    const trimmed_msg = std.mem.trimEnd(u8, message, "\n");

    var out: std.Io.Writer.Allocating = .init(repo.allocator);
    defer out.deinit();
    try out.writer.print("tree {s}\n", .{objects.formatOid(tree_oid)});
    try out.writer.print("parent {s}\n", .{objects.formatOid(first_parent)});
    try out.writer.print("parent {s}\n", .{objects.formatOid(second_parent)});
    try out.writer.print("author {s} <{s}> {d} +0000\n", .{ user_name, user_email, timestamp });
    try out.writer.print("committer {s} <{s}> {d} +0000\n\n", .{ user_name, user_email, timestamp });
    try out.writer.writeAll(trimmed_msg);
    try out.writer.writeByte('\n');

    const commit_oid = try repo.storeObject(.commit, out.written());

    const head_ref = try repo.head();
    defer if (head_ref) |h| repo.allocator.free(h);

    var oid_buf: [41]u8 = undefined;
    const oid_line = try std.mem.print(&oid_buf, "{s}\n", .{objects.formatOid(commit_oid)});
    try repo.write(head_ref orelse "HEAD", oid_line);

    const log_msg = try repo.allocator.print("merge: {s}", .{firstLine(trimmed_msg)});
    defer repo.allocator.free(log_msg);
    try appendHeadLog(repo, first_parent, commit_oid, user_name, user_email, timestamp, log_msg);

    return commit_oid;
}

/// Merges `target_rev` into `HEAD` using the requested `mode` (`normal`, `ff_only`, `no_ff`, `squash`).
pub fn merge(
    repo: Repo,
    target_rev: []const u8,
    mode: MergeMode,
    message_override: ?[]const u8,
) !MergeOutcome {
    const head_oid = try repo.resolve("HEAD");
    const target_oid = try graph.resolveRev(repo, target_rev);
    const head_commit = try graph.peel(repo, head_oid);
    const target_commit = try graph.peel(repo, target_oid);

    const base_oid = try graph.mergeBase(repo, head_commit, target_commit);
    if (base_oid) |boid| {
        if (oidEqual(boid, target_commit)) {
            return .up_to_date;
        }
        if (mode != .no_ff and mode != .squash and oidEqual(boid, head_commit)) {
            try mutate.reset(repo, target_commit, false, true);
            return .fast_forward;
        }
    }

    if (mode == .ff_only) {
        return error.NonFastForward;
    }

    const base_owned: ?[]worktree.Entry = if (base_oid) |boid| try worktree.tree(repo, boid) else null;
    defer if (base_owned) |entries| worktree.free(repo, entries);
    const base_entries: []const worktree.Entry = base_owned orelse &.{};

    const ours_entries = try worktree.tree(repo, head_commit);
    defer worktree.free(repo, ours_entries);
    const theirs_entries = try worktree.tree(repo, target_commit);
    defer worktree.free(repo, theirs_entries);

    const total_conflicts = try mergeTrees(repo, base_entries, ours_entries, theirs_entries, "HEAD", target_rev);

    const default_msg: ?[]u8 = if (message_override == null)
        try repo.allocator.print("Merge {s}\n", .{target_rev})
    else
        null;
    defer if (default_msg) |m| repo.allocator.free(m);
    const msg: []const u8 = message_override orelse (default_msg orelse "Merge\n");

    if (total_conflicts > 0) {
        if (mode != .squash) {
            var oid_buf: [41]u8 = undefined;
            const oid_line = try std.mem.print(&oid_buf, "{s}\n", .{objects.formatOid(target_commit)});
            try repo.write("MERGE_HEAD", oid_line);
            try repo.write("MERGE_MSG", msg);
        }
        return .conflicted;
    }

    if (mode == .squash) {
        try repo.write("SQUASH_MSG", msg);
        return .squashed;
    }

    _ = try createMergeCommit(repo, head_commit, target_commit, msg);
    return .merged;
}

fn deleteGitFileIfExists(repo: Repo, name: []const u8) !void {
    repo.git.deleteFile(repo.io, name) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

/// Aborts an in-progress merge, removing merge metadata and hard-resetting to `HEAD`.
pub fn abortMerge(repo: Repo) !void {
    const has_git_merge = blk: {
        _ = repo.git.statFile(repo.io, "MERGE_HEAD", .{}) catch |err| switch (err) {
            error.FileNotFound => break :blk false,
            else => return err,
        };
        break :blk true;
    };
    if (!has_git_merge) return error.NoMergeInProgress;

    const head_oid = try repo.resolve("HEAD");
    try deleteGitFileIfExists(repo, "MERGE_HEAD");
    try deleteGitFileIfExists(repo, "MERGE_MSG");
    try deleteGitFileIfExists(repo, "MERGE_MODE");
    try mutate.reset(repo, head_oid, true, false);
}

fn strLess(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// Writes deduplicated, sorted paths that have unmerged index stages (stage != 0).
pub fn unmergedPaths(repo: Repo, nul_terminated: bool, writer: *std.Io.Writer) !void {
    const entries = try worktree.index(repo);
    defer worktree.free(repo, entries);

    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(repo.allocator);

    for (entries) |entry| {
        if (entry.stage == 0) continue;
        if (paths.items.len >= worktree.max_entries) return error.TooManyFiles;
        try paths.append(repo.allocator, entry.path);
    }

    std.mem.sort([]const u8, paths.items, {}, strLess);

    const delim: u8 = if (nul_terminated) 0 else '\n';
    var prev: ?[]const u8 = null;
    for (paths.items) |path| {
        if (prev) |p| {
            if (std.mem.eql(u8, p, path)) continue;
        }
        try writer.writeAll(path);
        try writer.writeByte(delim);
        prev = path;
    }
}

/// Applies the diff introduced by `target_rev` onto `HEAD` via the 3-way merge engine.
pub fn cherryPick(repo: Repo, target_rev: []const u8) !MergeOutcome {
    const head_oid = try repo.resolve("HEAD");
    const head_commit = try graph.peel(repo, head_oid);

    const target_oid = try graph.resolveRev(repo, target_rev);
    const peeled = try graph.peelObject(repo, target_oid);
    defer repo.allocator.free(peeled.object.data);

    const parsed = try graph.parseCommitOf(repo, peeled.oid, peeled.object.data);

    const base_owned: ?[]worktree.Entry = if (parsed.parent_count > 0)
        try worktree.tree(repo, parsed.parents[0])
    else
        null;
    defer if (base_owned) |entries| worktree.free(repo, entries);
    const base_entries: []const worktree.Entry = base_owned orelse &.{};

    const ours_entries = try worktree.tree(repo, head_commit);
    defer worktree.free(repo, ours_entries);
    const theirs_entries = try worktree.tree(repo, peeled.oid);
    defer worktree.free(repo, theirs_entries);

    const total_conflicts = try mergeTrees(repo, base_entries, ours_entries, theirs_entries, "HEAD", target_rev);
    if (total_conflicts > 0) {
        var oid_buf: [41]u8 = undefined;
        const oid_line = try std.mem.print(&oid_buf, "{s}\n", .{objects.formatOid(peeled.oid)});
        try repo.write("CHERRY_PICK_HEAD", oid_line);
        return .conflicted;
    }

    _ = try stage.commit(repo, .{ .message = parsed.message });
    return .merged;
}

/// Iteratively removes a metadata directory under `parent_dir` without runtime recursion.
fn removeDirTreeIterative(allocator: std.mem.Allocator, io: std.Io, parent_dir: std.Io.Dir, name: []const u8) !void {
    const sub = parent_dir.openDir(io, name, .{ .follow_symlinks = false, .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer sub.close(io);

    var subdirs: std.ArrayList([]u8) = .empty;
    defer {
        for (subdirs.items) |d| allocator.free(d);
        subdirs.deinit(allocator);
    }

    {
        var walker = try sub.walk(allocator);
        defer Repo.finishWalk(&walker, io);
        var visits: usize = 0;
        while (try walker.next(io)) |entry| {
            visits += 1;
            if (visits > max_delete_entries) return error.TooManyFiles;
            if (entry.kind == .directory) {
                const copy = try allocator.dupe(u8, entry.path);
                errdefer allocator.free(copy);
                try subdirs.append(allocator, copy);
            } else {
                entry.dir.deleteFile(io, entry.basename) catch |err| switch (err) {
                    error.FileNotFound => {},
                    else => return err,
                };
            }
        }
    }

    var remaining = subdirs.items.len;
    while (remaining > 0) {
        remaining -= 1;
        sub.deleteDir(io, subdirs.items[remaining]) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }

    parent_dir.deleteDir(io, name) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

/// Aborts an in-progress rebase by hard-resetting to `orig-head` and deleting rebase state dirs.
pub fn abortRebase(repo: Repo) !void {
    const state_dirs = [_][]const u8{ "rebase-merge", "rebase-apply" };
    var orig_bytes: ?[]u8 = null;
    defer if (orig_bytes) |bytes| repo.allocator.free(bytes);
    var head_name_bytes: ?[]u8 = null;
    defer if (head_name_bytes) |bytes| repo.allocator.free(bytes);

    var path_buf: [64]u8 = undefined;
    for (state_dirs) |dir_name| {
        const orig_path = try std.mem.print(&path_buf, "{s}/orig-head", .{dir_name});
        const maybe_orig = repo.git.readFileAlloc(repo.io, orig_path, repo.allocator, .limited(256)) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (maybe_orig) |bytes| {
            orig_bytes = bytes;
            const head_path = try std.mem.print(&path_buf, "{s}/head-name", .{dir_name});
            head_name_bytes = repo.git.readFileAlloc(repo.io, head_path, repo.allocator, .limited(4096)) catch |err| switch (err) {
                error.FileNotFound => null,
                else => return err,
            };
            break;
        }
    }

    const orig_raw = orig_bytes orelse return error.NoRebaseInProgress;
    const orig_oid = try objects.parseOid(std.mem.trim(u8, orig_raw, " \t\r\n"));

    if (head_name_bytes) |raw_name| {
        const branch_ref = std.mem.trim(u8, raw_name, " \t\r\n");
        if (std.mem.startsWith(u8, branch_ref, "refs/heads/") and Repo.validRef(branch_ref)) {
            var head_buf: [4104]u8 = undefined;
            const head_line = std.mem.print(&head_buf, "ref: {s}\n", .{branch_ref}) catch return error.InvalidRef;
            try repo.write("HEAD", head_line);
        }
    }

    try mutate.reset(repo, orig_oid, true, true);
    try deleteGitFileIfExists(repo, "CHERRY_PICK_HEAD");
    for (state_dirs) |dir_name| {
        try removeDirTreeIterative(repo.allocator, repo.io, repo.git, dir_name);
    }
}

fn writeRebaseConflictState(repo: Repo, orig_head: objects.Oid, head_ref: ?[]const u8) !void {
    repo.git.createDir(repo.io, "rebase-merge", .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    const state_dir = try repo.git.openDir(repo.io, "rebase-merge", .{ .follow_symlinks = false });
    defer state_dir.close(repo.io);

    var oid_buf: [41]u8 = undefined;
    const oid_line = try std.mem.print(&oid_buf, "{s}\n", .{objects.formatOid(orig_head)});
    {
        const file = try state_dir.createFile(repo.io, "orig-head", .{ .truncate = true });
        defer file.close(repo.io);
        try file.writeStreamingAll(repo.io, oid_line);
    }
    if (head_ref) |ref_name| {
        var ref_buf: [4104]u8 = undefined;
        const ref_line = std.mem.print(&ref_buf, "{s}\n", .{ref_name}) catch return error.InvalidRef;
        const file = try state_dir.createFile(repo.io, "head-name", .{ .truncate = true });
        defer file.close(repo.io);
        try file.writeStreamingAll(repo.io, ref_line);
    }
}

/// Replays linear local commits from `HEAD` back to `mergeBase(HEAD, onto_oid)` onto `onto_oid`.
/// Used by `pull --rebase`.
pub fn replayLinear(repo: Repo, onto_oid: objects.Oid) !MergeOutcome {
    const head_oid = try repo.resolve("HEAD");
    const head_commit = try graph.peel(repo, head_oid);
    const onto_commit = try graph.peel(repo, onto_oid);

    const lca = try graph.mergeBase(repo, head_commit, onto_commit);
    if (lca) |base| {
        if (oidEqual(base, onto_commit)) {
            return .up_to_date;
        }
        if (oidEqual(base, head_commit)) {
            try mutate.reset(repo, onto_commit, false, true);
            return .fast_forward;
        }
    }

    const head_ref = try repo.head();
    defer if (head_ref) |h| repo.allocator.free(h);

    var commits: std.ArrayList(objects.Oid) = .empty;
    defer commits.deinit(repo.allocator);

    var current = head_commit;
    var header: graph.CommitHeader = undefined;
    for (0..max_replay_commits) |_| {
        if (lca) |base| {
            if (oidEqual(current, base)) break;
        }
        try commits.append(repo.allocator, current);
        const obj = try repo.object(current);
        defer repo.allocator.free(obj.data);
        if (obj.kind != .commit) return error.NotCommit;
        try graph.parseHeaderOf(repo, current, obj.data, &header);
        if (header.parent_count > 1) return error.UnsupportedMergeReplay;
        if (header.parent_count == 0) break;
        current = header.parents[0];
    } else {
        return error.TooManyCommits;
    }

    std.mem.reverse(objects.Oid, commits.items);

    try mutate.reset(repo, onto_commit, false, true);

    for (commits.items) |commit_oid| {
        const hex = objects.formatOid(commit_oid);
        const outcome = try cherryPick(repo, &hex);
        if (outcome == .conflicted) {
            try writeRebaseConflictState(repo, head_commit, head_ref);
            return .conflicted;
        }
    }

    return .merged;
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
        try repo.write("config", "[user]\n\tname = Merge Tester\n\temail = merge@example.invalid\n");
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

    fn commitAll(self: *TestRepo, message: []const u8) !objects.Oid {
        try stage.add(self.repo, true, &.{});
        return stage.commit(self.repo, .{ .message = message });
    }
};

test "mergeLines performs clean 3-way merge for non-overlapping edits and identical edits" {
    const allocator = std.testing.allocator;
    const base = "line1\nline2\nline3\nline4\n";
    const ours = "LINE1\nline2\nline3\nline4\n";
    const theirs = "line1\nline2\nline3\nLINE4\n";

    const clean = try mergeLines(allocator, base, ours, theirs, "HEAD", "feat");
    defer allocator.free(clean.data);
    try std.testing.expectEqual(@as(usize, 0), clean.conflicts);
    try std.testing.expectEqualStrings("LINE1\nline2\nline3\nLINE4\n", clean.data);

    // Identical change on both sides plus a non-overlapping change.
    const ours_same = "SAME\nline2\nline3\nOURS\n";
    const theirs_same = "SAME\nline2\nline3\nline4\n";
    const same_res = try mergeLines(allocator, base, ours_same, theirs_same, "HEAD", "feat");
    defer allocator.free(same_res.data);
    try std.testing.expectEqual(@as(usize, 0), same_res.conflicts);
    try std.testing.expectEqualStrings("SAME\nline2\nline3\nOURS\n", same_res.data);
}

test "mergeLines emits standard Git conflict markers on overlapping edits" {
    const allocator = std.testing.allocator;
    const base = "header\nmiddle\nfooter\n";
    const ours = "header\nours-middle\nfooter\n";
    const theirs = "header\ntheirs-middle\nfooter\n";

    const res = try mergeLines(allocator, base, ours, theirs, "HEAD", "topic");
    defer allocator.free(res.data);
    try std.testing.expectEqual(@as(usize, 1), res.conflicts);
    try std.testing.expectEqualStrings(
        "header\n<<<<<<< HEAD\nours-middle\n=======\ntheirs-middle\n>>>>>>> topic\nfooter\n",
        res.data,
    );
}

test "merge supports fast-forward, no-ff 2-parent merge, and squash" {
    var tr = try TestRepo.init();
    defer tr.deinit();

    // Base commit on main.
    try tr.writeFile("shared.txt", "a\nb\nc\n");
    const base_c = try tr.commitAll("base");

    // Branch feat with a linear commit.
    try mutate.checkoutNewBranch(tr.repo, "feat", null);
    try tr.writeFile("feat.txt", "from feat\n");
    const feat_c = try tr.commitAll("feat commit");

    // Back to main: fast-forward merge.
    try mutate.checkout(tr.repo, "main");
    try std.testing.expectEqual(MergeOutcome.fast_forward, try merge(tr.repo, "feat", .normal, null));
    try std.testing.expectEqual(feat_c, try tr.repo.resolve("HEAD"));
    try std.testing.expectEqual(MergeOutcome.up_to_date, try merge(tr.repo, "feat", .normal, null));

    // Reset main back to base and do --no-ff 2-parent merge.
    try mutate.reset(tr.repo, base_c, true, true);
    try std.testing.expectEqual(MergeOutcome.merged, try merge(tr.repo, "feat", .no_ff, "Merge feat no-ff"));
    const no_ff_head = try tr.repo.resolve("HEAD");
    {
        const obj = try tr.repo.object(no_ff_head);
        defer tr.repo.allocator.free(obj.data);
        const parsed = try graph.parseCommit(obj.data);
        try std.testing.expectEqual(@as(usize, 2), parsed.parent_count);
        try std.testing.expectEqual(base_c, parsed.parents[0]);
        try std.testing.expectEqual(feat_c, parsed.parents[1]);
        try std.testing.expectEqualStrings("Merge feat no-ff\n", parsed.message);
    }

    // Reset main back to base and test --squash (stages without committing).
    try mutate.reset(tr.repo, base_c, true, true);
    try std.testing.expectEqual(MergeOutcome.squashed, try merge(tr.repo, "feat", .squash, null));
    try std.testing.expectEqual(base_c, try tr.repo.resolve("HEAD"));
    const feat_bytes = try tr.readFile("feat.txt");
    defer tr.repo.allocator.free(feat_bytes);
    try std.testing.expectEqualStrings("from feat\n", feat_bytes);
    const squash_msg = try tr.repo.read("SQUASH_MSG");
    defer tr.repo.allocator.free(squash_msg);
    try std.testing.expect(squash_msg.len > 0);
}

test "merge conflict records stages 1/2/3, unmergedPaths lists them, and abortMerge restores HEAD" {
    var tr = try TestRepo.init();
    defer tr.deinit();

    try tr.writeFile("conflict.txt", "top\nbase\nbottom\n");
    try tr.writeFile("clean.txt", "one\ntwo\nthree\n");
    const base_c = try tr.commitAll("base");

    try mutate.checkoutNewBranch(tr.repo, "side", null);
    try tr.writeFile("conflict.txt", "top\nside-val\nbottom\n");
    try tr.writeFile("clean.txt", "one\ntwo\nTHREE\n");
    const side_c = try tr.commitAll("side changes");

    try mutate.checkout(tr.repo, "main");
    try tr.writeFile("conflict.txt", "top\nmain-val\nbottom\n");
    try tr.writeFile("clean.txt", "ONE\ntwo\nthree\n");
    const main_c = try tr.commitAll("main changes");
    _ = base_c;

    // --ff-only must reject diverged branches.
    try std.testing.expectError(error.NonFastForward, merge(tr.repo, "side", .ff_only, null));

    // Normal 3-way merge produces a conflict on conflict.txt and clean merge on clean.txt.
    try std.testing.expectEqual(MergeOutcome.conflicted, try merge(tr.repo, "side", .normal, null));

    const conflict_bytes = try tr.readFile("conflict.txt");
    defer tr.repo.allocator.free(conflict_bytes);
    try std.testing.expectEqualStrings(
        "top\n<<<<<<< HEAD\nmain-val\n=======\nside-val\n>>>>>>> side\nbottom\n",
        conflict_bytes,
    );

    const clean_bytes = try tr.readFile("clean.txt");
    defer tr.repo.allocator.free(clean_bytes);
    try std.testing.expectEqualStrings("ONE\ntwo\nTHREE\n", clean_bytes);

    // Verify MERGE_HEAD contains side_c.
    const merge_head_raw = try tr.repo.read("MERGE_HEAD");
    defer tr.repo.allocator.free(merge_head_raw);
    try std.testing.expectEqual(side_c, try objects.parseOid(std.mem.trim(u8, merge_head_raw, "\r\n")));

    // Verify index has stages 1, 2, 3 for conflict.txt and stage 0 for clean.txt.
    {
        const entries = try worktree.index(tr.repo);
        defer worktree.free(tr.repo, entries);
        try std.testing.expectEqual(@as(usize, 4), entries.len);
        try std.testing.expectEqualStrings("clean.txt", entries[0].path);
        try std.testing.expectEqual(@as(u2, 0), entries[0].stage);
        try std.testing.expectEqualStrings("conflict.txt", entries[1].path);
        try std.testing.expectEqual(@as(u2, 1), entries[1].stage);
        try std.testing.expectEqualStrings("conflict.txt", entries[2].path);
        try std.testing.expectEqual(@as(u2, 2), entries[2].stage);
        try std.testing.expectEqualStrings("conflict.txt", entries[3].path);
        try std.testing.expectEqual(@as(u2, 3), entries[3].stage);
    }

    // Verify unmergedPaths output (newline and NUL-delimited).
    {
        var out: std.Io.Writer.Allocating = .init(tr.repo.allocator);
        defer out.deinit();
        try unmergedPaths(tr.repo, false, &out.writer);
        try std.testing.expectEqualStrings("conflict.txt\n", out.written());

        out.clearRetainingCapacity();
        try unmergedPaths(tr.repo, true, &out.writer);
        try std.testing.expectEqualStrings("conflict.txt\x00", out.written());
    }

    // Abort merge restores HEAD worktree, clears stages, and deletes MERGE_HEAD.
    try abortMerge(tr.repo);
    try std.testing.expectEqual(main_c, try tr.repo.resolve("HEAD"));
    try std.testing.expectError(error.NoMergeInProgress, abortMerge(tr.repo));

    const restored_conflict = try tr.readFile("conflict.txt");
    defer tr.repo.allocator.free(restored_conflict);
    try std.testing.expectEqualStrings("top\nmain-val\nbottom\n", restored_conflict);

    const entries_after = try worktree.index(tr.repo);
    defer worktree.free(tr.repo, entries_after);
    for (entries_after) |entry| {
        try std.testing.expectEqual(@as(u2, 0), entry.stage);
    }
}

test "cherryPick and replayLinear with abortRebase operate cleanly" {
    var tr = try TestRepo.init();
    defer tr.deinit();

    try tr.writeFile("file.txt", "line1\nline2\nline3\n");
    _ = try tr.commitAll("base");

    try mutate.checkoutNewBranch(tr.repo, "topic", null);
    try tr.writeFile("file.txt", "line1\nline2\nLINE3\n");
    try tr.writeFile("topic.txt", "topic\n");
    const topic_c = try tr.commitAll("topic edit");

    try mutate.checkout(tr.repo, "main");
    try tr.writeFile("file.txt", "LINE1\nline2\nline3\n");
    const main_c = try tr.commitAll("main edit");

    // Cherry-pick topic_c onto main.
    const topic_hex = objects.formatOid(topic_c);
    try std.testing.expectEqual(MergeOutcome.merged, try cherryPick(tr.repo, &topic_hex));
    const picked_head = try tr.repo.resolve("HEAD");
    try std.testing.expect(!oidEqual(picked_head, main_c));
    {
        const merged_file = try tr.readFile("file.txt");
        defer tr.repo.allocator.free(merged_file);
        try std.testing.expectEqualStrings("LINE1\nline2\nLINE3\n", merged_file);
        const topic_file = try tr.readFile("topic.txt");
        defer tr.repo.allocator.free(topic_file);
        try std.testing.expectEqualStrings("topic\n", topic_file);
    }

    // Reset main back to main_c and replay main's linear commit onto topic via replayLinear.
    try mutate.reset(tr.repo, main_c, true, true);
    try std.testing.expectEqual(MergeOutcome.merged, try replayLinear(tr.repo, topic_c));
    const rebased_head = try tr.repo.resolve("HEAD");
    try std.testing.expect(try graph.contains(tr.repo, topic_c, rebased_head));
    {
        const merged_file = try tr.readFile("file.txt");
        defer tr.repo.allocator.free(merged_file);
        try std.testing.expectEqualStrings("LINE1\nline2\nLINE3\n", merged_file);
    }

    // Verify abortRebase restores orig-head and removes rebase-merge dir.
    try writeRebaseConflictState(tr.repo, main_c, "refs/heads/main");
    try abortRebase(tr.repo);
    try std.testing.expectEqual(main_c, try tr.repo.resolve("HEAD"));
    try std.testing.expectError(error.NoRebaseInProgress, abortRebase(tr.repo));
}

test "merge refuses to overwrite local changes" {
    var tr = try TestRepo.init();
    defer tr.deinit();

    try tr.writeFile("a.txt", "1\n");
    try tr.writeFile("b.txt", "1\n");
    _ = try tr.commitAll("base");
    try mutate.checkoutNewBranch(tr.repo, "side", null);
    try tr.writeFile("a.txt", "2\n");
    try tr.writeFile("new.txt", "side\n");
    _ = try tr.commitAll("side");
    try mutate.checkout(tr.repo, "main");
    try tr.writeFile("b.txt", "3\n");
    const main_c = try tr.commitAll("main");

    // An edit in a file that the merge changes, an untracked file in its way, and a staged change.
    try tr.writeFile("a.txt", "mine\n");
    try std.testing.expectError(error.WorktreeConflict, merge(tr.repo, "side", .normal, null));
    const mine = try tr.readFile("a.txt");
    defer tr.repo.allocator.free(mine);
    try std.testing.expectEqualStrings("mine\n", mine);
    try tr.writeFile("a.txt", "1\n");
    try tr.writeFile("new.txt", "untracked\n");
    try std.testing.expectError(error.UntrackedConflict, merge(tr.repo, "side", .normal, null));
    try tr.repo.dir.deleteFile(tr.repo.io, "new.txt");
    try tr.writeFile("b.txt", "staged\n");
    try stage.add(tr.repo, true, &.{});
    try std.testing.expectError(error.WorktreeConflict, merge(tr.repo, "side", .normal, null));
    try std.testing.expectEqual(main_c, try tr.repo.resolve("HEAD"));

    // An edit in a file that the merge leaves alone stays, and stays visible.
    try mutate.reset(tr.repo, main_c, true, true);
    try tr.writeFile("b.txt", "edited\n");
    try std.testing.expectEqual(MergeOutcome.merged, try merge(tr.repo, "side", .normal, null));
    const edited = try tr.readFile("b.txt");
    defer tr.repo.allocator.free(edited);
    try std.testing.expectEqualStrings("edited\n", edited);
}
