// SPDX-License-Identifier: GPL-3.0-only
const config_file = @import("config.zig");
const std = @import("std");
const Repo = @import("Repo.zig");
const cli = @import("cli.zig");
const display = @import("display.zig");
const mutate = @import("mutate.zig");
const transport = @import("transport.zig");
const ignore = @import("ignore.zig");
const worktree = @import("worktree.zig");
const graph = @import("graph.zig");
const objects = @import("objects.zig");
const diff = @import("diff.zig");
const stage = @import("stage.zig");
const worktrees = @import("worktrees.zig");
const merge = @import("merge.zig");
const update = @import("update.zig");
const sparse = @import("sparse.zig");

const max_fsck_links: usize = 2000000;
const max_commit_message_bytes: usize = 1024 * 1024;
const max_batch_check_lines: usize = 100_000;

inline fn orderFast(a: []const u8, b: []const u8) std.math.Order {
    const n = @min(a.len, b.len);
    if (n > 0 and a[0] != b[0]) return if (a[0] < b[0]) .lt else .gt;
    var i: usize = 0;
    while (i + 16 <= n) : (i += 16) {
        const va: @Vector(16, u8) = a[i..][0..16].*;
        const vb: @Vector(16, u8) = b[i..][0..16].*;
        const diff_mask: u16 = ~@as(u16, @bitCast(va == vb));
        if (diff_mask != 0) {
            const idx = i + @as(usize, @ctz(diff_mask));
            return std.math.order(a[idx], b[idx]);
        }
    }
    while (i < n) : (i += 1) {
        if (a[i] != b[i]) return std.math.order(a[i], b[i]);
    }
    return std.math.order(a.len, b.len);
}

inline fn oidEql(a: objects.Oid, b: objects.Oid) bool {
    const va: @Vector(16, u8) = a[0..16].*;
    const vb: @Vector(16, u8) = b[0..16].*;
    const ta: @Vector(4, u8) = a[16..20].*;
    const tb: @Vector(4, u8) = b[16..20].*;
    return @reduce(.And, va == vb) and @reduce(.And, ta == tb);
}

inline fn eqlFast(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var i: usize = 0;
    while (i + 16 <= a.len) : (i += 16) {
        const va: @Vector(16, u8) = a[i..][0..16].*;
        const vb: @Vector(16, u8) = b[i..][0..16].*;
        if (!@reduce(.And, va == vb)) return false;
    }
    if (i + 8 <= a.len) {
        const va: @Vector(8, u8) = a[i..][0..8].*;
        const vb: @Vector(8, u8) = b[i..][0..8].*;
        if (!@reduce(.And, va == vb)) return false;
        i += 8;
    }
    if (i + 4 <= a.len) {
        const va: @Vector(4, u8) = a[i..][0..4].*;
        const vb: @Vector(4, u8) = b[i..][0..4].*;
        if (!@reduce(.And, va == vb)) return false;
        i += 4;
    }
    while (i < a.len) : (i += 1) {
        if (a[i] != b[i]) return false;
    }
    return true;
}

fn entryLess(_: void, a: worktree.Entry, b: worktree.Entry) bool {
    return orderFast(a.path, b.path) == .lt;
}

fn ensureSorted(entries: []worktree.Entry) void {
    if (entries.len < 2) return;
    for (1..entries.len) |i| {
        if (orderFast(entries[i - 1].path, entries[i].path) == .gt) {
            std.mem.sort(worktree.Entry, entries, {}, entryLess);
            return;
        }
    }
}

const SuffixKey = struct {
    name: []const u8,
    offset: usize,
};

fn comparePathToEntry(key: []const u8, entry: worktree.Entry) std.math.Order {
    return orderFast(key, entry.path);
}

fn compareSuffixToEntry(key: SuffixKey, entry: worktree.Entry) std.math.Order {
    if (entry.path.len < key.offset) return .gt;
    return orderFast(key.name, entry.path[key.offset..]);
}

fn compareDirPrefixSuffix(key: SuffixKey, entry: worktree.Entry) std.math.Order {
    if (entry.path.len < key.offset) return .gt;
    const suffix = entry.path[key.offset..];
    const min_len = @min(key.name.len, suffix.len);
    const prefix_ord = orderFast(key.name[0..min_len], suffix[0..min_len]);
    if (prefix_ord != .eq) return prefix_ord;
    if (suffix.len <= key.name.len) return .gt;
    const next_byte = suffix[key.name.len];
    if ('/' < next_byte) return .lt;
    if ('/' > next_byte) return .gt;
    return if (suffix.len == key.name.len + 1) .eq else .lt;
}

fn compareDirEndSuffix(key: SuffixKey, entry: worktree.Entry) std.math.Order {
    if (entry.path.len < key.offset) return .gt;
    const suffix = entry.path[key.offset..];
    const min_len = @min(key.name.len, suffix.len);
    const prefix_ord = orderFast(key.name[0..min_len], suffix[0..min_len]);
    if (prefix_ord != .eq) return prefix_ord;
    if (suffix.len <= key.name.len) return .gt;
    const next_byte = suffix[key.name.len];
    if ('0' < next_byte) return .lt;
    if ('0' > next_byte) return .gt;
    return if (suffix.len == key.name.len + 1) .eq else .lt;
}

const EntryRange = struct {
    start: usize,
    end: usize,
};

fn dirEntryRangeSuffix(
    entries: []const worktree.Entry,
    start: usize,
    end: usize,
    name: []const u8,
    offset: usize,
) EntryRange {
    if (start >= end) return .{ .start = start, .end = start };
    const local_slice = entries[start..end];
    const key: SuffixKey = .{ .name = name, .offset = offset };
    const rel_start = std.sort.lowerBound(worktree.Entry, local_slice, key, compareDirPrefixSuffix);
    if (rel_start >= local_slice.len) return .{ .start = start, .end = start };
    const first_full = local_slice[rel_start].path;
    if (first_full.len <= offset + name.len) return .{ .start = start, .end = start };
    const first = first_full[offset..];
    if (!std.mem.startsWith(u8, first, name) or first[name.len] != '/') {
        return .{ .start = start, .end = start };
    }
    const rest = local_slice[rel_start..];
    const rel_len = std.sort.lowerBound(worktree.Entry, rest, key, compareDirEndSuffix);
    const sub_start = start + rel_start;
    return .{ .start = sub_start, .end = sub_start + rel_len };
}

fn isTracked(entries: []const worktree.Entry, path: []const u8) bool {
    const idx = std.sort.lowerBound(worktree.Entry, entries, path, comparePathToEntry);
    return idx < entries.len and std.mem.eql(u8, entries[idx].path, path);
}

fn gitlinkIndex(entries: []const worktree.Entry, path: []const u8) ?usize {
    const idx = std.sort.lowerBound(worktree.Entry, entries, path, comparePathToEntry);
    if (idx >= entries.len or entries[idx].mode != 0o160000 or !std.mem.eql(u8, entries[idx].path, path)) return null;
    return idx;
}

const max_status_walk_depth: usize = 256;

const StatusWalkFrame = struct {
    dir: std.Io.Dir,
    iter: std.Io.Dir.Iterator,
    prefix_len: usize,
    slice_start: usize,
    slice_end: usize,
};

const FastStat = struct {
    kind: std.Io.File.Kind,
    mode: u32,
    size: u64,
    inode: u64,
    mtime_sec: i64,
    mtime_nsec: u32,
};

fn modeFromStat(stat: std.Io.File.Stat) ?u32 {
    return switch (stat.kind) {
        .sym_link => 0o120000,
        .file => if ((stat.permissions.toMode() & 0o111) != 0) @as(u32, 0o100755) else @as(u32, 0o100644),
        .block_device, .character_device, .directory, .named_pipe, .unix_domain_socket, .whiteout, .door, .event_port, .unknown => null,
    };
}

fn statFastInDir(io: std.Io, dir: std.Io.Dir, name: []const u8) !?FastStat {
    if (@import("builtin").os.tag == .linux and name.len < 256) {
        var name_buf: [256]u8 = undefined;
        objects.copyBytes(name_buf[0..name.len], name);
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

fn statMatchesEntry(stat: FastStat, entry: worktree.Entry, mode: u32, index_mtime_ns: ?i96) bool {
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

noinline fn hashWorktreeEntry(io: std.Io, dir: std.Io.Dir, name: []const u8, stat: FastStat) !objects.Oid {
    if (stat.kind == .sym_link) {
        var link_buf: [4096]u8 = undefined;
        const length = try dir.readLink(io, name, &link_buf);
        return try objects.hash(.blob, link_buf[0..length]);
    }
    const file = try dir.openFile(io, name, .{});
    defer file.close(io);
    return try hashOpenFile(io, file, stat.size);
}

fn inspectTrackedInDir(
    io: std.Io,
    dir: std.Io.Dir,
    name: []const u8,
    initial_stat: ?FastStat,
    entries: []const worktree.Entry,
    first_idx: usize,
    slice_end: usize,
    name_offset: usize,
    full_len: usize,
    index_mtime_ns: ?i96,
    wt_status: []u8,
) !void {
    const stat = initial_stat orelse (try statFastInDir(io, dir, name) orelse return);
    if (stat.mode == 0) return;
    const mode = stat.mode;
    var computed_oid: ?objects.Oid = null;
    var j: usize = first_idx;
    while (j < slice_end) : (j += 1) {
        const entry = entries[j];
        if (j > first_idx) {
            if (entry.path.len != full_len or !eqlFast(entry.path[name_offset..], name)) break;
        }
        if ((mode & 0o170000) != (entry.mode & 0o170000)) {
            wt_status[j] = 'T';
            continue;
        }
        if (mode != entry.mode) {
            wt_status[j] = 'M';
            continue;
        }
        if ((stat.kind == .file or stat.kind == .sym_link) and statMatchesEntry(stat, entry, mode, index_mtime_ns)) {
            wt_status[j] = ' ';
            continue;
        }
        const oid = computed_oid orelse blk: {
            const hashed = try hashWorktreeEntry(io, dir, name, stat);
            computed_oid = hashed;
            break :blk hashed;
        };
        wt_status[j] = if (oidEql(oid, entry.oid)) ' ' else 'M';
    }
}

fn isIgnoredWithAncestors(matcher: *ignore.Matcher, path: []const u8, directory: bool) !bool {
    var pos: usize = 0;
    for (0..max_status_walk_depth) |_| {
        const slash = std.mem.findScalarPos(u8, path, pos, '/') orelse break;
        if (try matcher.isIgnored(path[0..slash], true)) return true;
        pos = slash + 1;
    }
    return try matcher.isIgnored(path, directory);
}

const TopDirTask = struct {
    name: []u8,
    slice_start: usize,
    slice_end: usize,
};

const StatusWorkerState = struct {
    matcher: *ignore.Matcher,
    ignored_paths: *std.ArrayList([]u8),
    untracked: *std.ArrayList([]u8),
    visited: usize,
};

const StatusWorkContext = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    root_dir: std.Io.Dir,
    entries: []const worktree.Entry,
    index_mtime_ns: ?i96,
    pathspecs: *const diff.Pathspecs,
    show_ignored: bool,
    wt_status: []u8,
    tasks: []const TopDirTask,
    next_task: std.atomic.Value(usize),
};

fn walkStatusSubtree(
    allocator: std.mem.Allocator,
    io: std.Io,
    stack: []StatusWalkFrame,
    path_buf: *[4096]u8,
    root_child_dir: std.Io.Dir,
    prefix: []const u8,
    slice_start: usize,
    slice_end: usize,
    entries: []const worktree.Entry,
    index_mtime_ns: ?i96,
    pathspecs: *const diff.Pathspecs,
    show_ignored: bool,
    matcher: *ignore.Matcher,
    wt_status: []u8,
    ignored_paths: *std.ArrayList([]u8),
    untracked: *std.ArrayList([]u8),
    visited: *usize,
) !void {
    if (prefix.len > path_buf.len) return error.UnsafeTreePath;
    objects.copyBytes(path_buf[0..prefix.len], prefix);
    var depth: usize = 1;
    defer {
        while (depth > 1) {
            depth -= 1;
            stack[depth].dir.close(io);
        }
    }
    stack[0] = .{
        .dir = root_child_dir,
        .iter = root_child_dir.iterateAssumeFirstIteration(),
        .prefix_len = prefix.len,
        .slice_start = slice_start,
        .slice_end = slice_end,
    };

    while (depth > 0) {
        const frame = &stack[depth - 1];
        const maybe_entry = try frame.iter.next(io);
        const dir_entry = maybe_entry orelse {
            if (depth > 1) frame.dir.close(io);
            depth -= 1;
            continue;
        };
        visited.* += 1;
        if (visited.* > worktree.max_entries) return error.TooManyFiles;
        if (std.ascii.eqlIgnoreCase(dir_entry.name, ".git")) continue;

        const extra_slash: usize = if (frame.prefix_len > 0) 1 else 0;
        const name_offset = try std.math.add(usize, frame.prefix_len, extra_slash);
        const full_len = try std.math.add(usize, name_offset, dir_entry.name.len);
        if (full_len > path_buf.len) return error.UnsafeTreePath;

        var cached_stat: ?FastStat = null;
        var kind = dir_entry.kind;
        if (kind == .unknown) {
            const st = try statFastInDir(io, frame.dir, dir_entry.name) orelse continue;
            cached_stat = st;
            kind = st.kind;
        }

        const dir_slice = entries[frame.slice_start..frame.slice_end];
        if (kind == .directory) {
            if (extra_slash == 1) path_buf[frame.prefix_len] = '/';
            objects.copyBytes(path_buf[name_offset..full_len], dir_entry.name);
            const full_path = path_buf[0..full_len];
            if (gitlinkIndex(dir_slice, full_path)) |index| {
                const unchanged = try worktree.gitlinkMatches(allocator, io, frame.dir, dir_entry.name, dir_slice[index]);
                wt_status[frame.slice_start + index] = if (unchanged) ' ' else 'M';
                continue;
            }
            const sub_range = dirEntryRangeSuffix(entries, frame.slice_start, frame.slice_end, dir_entry.name, name_offset);
            var should_descend = false;
            if (sub_range.end > sub_range.start) {
                should_descend = true;
            } else if (dir_slice.len > 0 and isTracked(dir_slice, full_path)) {
                should_descend = true;
            } else if (try isIgnoredWithAncestors(matcher, full_path, true)) {
                if (show_ignored and (pathspecs.len == 0 or try pathspecs.matches(full_path))) {
                    if (ignored_paths.items.len >= worktree.max_entries) return error.TooManyFiles;
                    try ignored_paths.ensureUnusedCapacity(allocator, 1);
                    const path = try allocator.print("{s}/", .{full_path});
                    ignored_paths.appendAssumeCapacity(path);
                }
            } else {
                const collapse_dir = pathspecs.len == 0 or try pathspecs.matches(full_path);
                if (collapse_dir) {
                    if (try hasUntrackedFile(io, allocator, frame.dir, dir_entry.name, matcher, pathspecs, full_path)) {
                        if (untracked.items.len >= worktree.max_entries) return error.TooManyFiles;
                        try untracked.ensureUnusedCapacity(allocator, 1);
                        const path = try allocator.print("{s}/", .{full_path});
                        untracked.appendAssumeCapacity(path);
                    } else if (show_ignored) {
                        should_descend = true;
                    }
                } else {
                    should_descend = true;
                }
            }
            if (should_descend) {
                if (depth >= max_status_walk_depth) return error.PathTooDeep;
                const child_dir = frame.dir.openDir(io, dir_entry.name, .{
                    .iterate = true,
                    .follow_symlinks = false,
                }) catch |err| switch (err) {
                    error.FileNotFound, error.NotDir, error.SymLinkLoop => continue,
                    else => return err,
                };
                stack[depth] = .{
                    .dir = child_dir,
                    .iter = child_dir.iterateAssumeFirstIteration(),
                    .prefix_len = full_len,
                    .slice_start = sub_range.start,
                    .slice_end = sub_range.end,
                };
                depth += 1;
            }
        } else {
            if (dir_slice.len > 0) {
                const suffix_key: SuffixKey = .{ .name = dir_entry.name, .offset = name_offset };
                const local_idx = std.sort.lowerBound(worktree.Entry, dir_slice, suffix_key, compareSuffixToEntry);
                if (local_idx < dir_slice.len and
                    dir_slice[local_idx].path.len == full_len and
                    eqlFast(dir_slice[local_idx].path[name_offset..], dir_entry.name))
                {
                    const first_idx = frame.slice_start + local_idx;
                    if (pathspecs.len == 0 or try pathspecs.matches(dir_slice[local_idx].path)) {
                        try inspectTrackedInDir(
                            io,
                            frame.dir,
                            dir_entry.name,
                            cached_stat,
                            entries,
                            first_idx,
                            frame.slice_end,
                            name_offset,
                            full_len,
                            index_mtime_ns,
                            wt_status,
                        );
                    }
                    continue;
                }
            }
            if (extra_slash == 1) path_buf[frame.prefix_len] = '/';
            objects.copyBytes(path_buf[name_offset..full_len], dir_entry.name);
            const full_path = path_buf[0..full_len];
            if (try isIgnoredWithAncestors(matcher, full_path, false)) {
                if (show_ignored and (pathspecs.len == 0 or try pathspecs.matches(full_path))) {
                    if (ignored_paths.items.len >= worktree.max_entries) return error.TooManyFiles;
                    try ignored_paths.ensureUnusedCapacity(allocator, 1);
                    const path = try allocator.dupe(u8, full_path);
                    ignored_paths.appendAssumeCapacity(path);
                }
                continue;
            }
            if (pathspecs.len > 0 and !try pathspecs.matches(full_path)) continue;
            if (untracked.items.len >= worktree.max_entries) return error.TooManyFiles;
            try untracked.ensureUnusedCapacity(allocator, 1);
            const path = try allocator.dupe(u8, full_path);
            untracked.appendAssumeCapacity(path);
        }
    }
}

fn statusWorkerRun(ctx: *StatusWorkContext, state: *StatusWorkerState) !void {
    const stack = try ctx.allocator.alloc(StatusWalkFrame, max_status_walk_depth);
    defer ctx.allocator.free(stack);
    var path_buf: [4096]u8 = @splat(0);
    for (0..ctx.tasks.len) |_| {
        const task_idx = ctx.next_task.fetchAdd(1, .seq_cst);
        if (task_idx >= ctx.tasks.len) break;
        const task = ctx.tasks[task_idx];
        const child_dir = ctx.root_dir.openDir(ctx.io, task.name, .{
            .iterate = true,
            .follow_symlinks = false,
        }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.SymLinkLoop => continue,
            else => return err,
        };
        defer child_dir.close(ctx.io);
        try walkStatusSubtree(
            ctx.allocator,
            ctx.io,
            stack,
            &path_buf,
            child_dir,
            task.name,
            task.slice_start,
            task.slice_end,
            ctx.entries,
            ctx.index_mtime_ns,
            ctx.pathspecs,
            ctx.show_ignored,
            state.matcher,
            ctx.wt_status,
            state.ignored_paths,
            state.untracked,
            &state.visited,
        );
    }
}

/// Rewrites `url` using the longest matching `url.<base>.insteadOf` override from `-c` or `GIT_CONFIG_COUNT`.
/// Caller frees the returned slice.
fn rewriteUrlInsteadOf(allocator: std.mem.Allocator, invocation: cli.Invocation, url: []const u8) ![]u8 {
    var best_prefix: []const u8 = "";
    var best_base: []const u8 = "";
    for (invocation.config_overrides[0..invocation.config_override_count]) |ov| {
        if (!std.ascii.startsWithIgnoreCase(ov.key, "url.")) continue;
        if (!std.ascii.endsWithIgnoreCase(ov.key, ".insteadOf")) continue;
        if (ov.key.len <= 4 + 10) continue;
        const base = ov.key[4 .. ov.key.len - 10];
        if (ov.value.len == 0 or !std.mem.startsWith(u8, url, ov.value)) continue;
        if (ov.value.len > best_prefix.len) {
            best_prefix = ov.value;
            best_base = base;
        }
    }
    if (best_prefix.len == 0) return allocator.dupe(u8, url);
    return allocator.print("{s}{s}", .{ best_base, url[best_prefix.len..] });
}

fn tryStandaloneLsRemote(
    allocator: std.mem.Allocator,
    io: std.Io,
    invocation: cli.Invocation,
    output: *std.Io.Writer,
) !bool {
    var heads_only = false;
    var tags_only = false;
    var show_symref = false;
    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(allocator);
    var after_dash = false;
    for (invocation.args) |arg| {
        if (!after_dash and std.mem.eql(u8, arg, "--")) {
            after_dash = true;
            continue;
        }
        if (!after_dash and std.mem.eql(u8, arg, "--heads")) {
            heads_only = true;
            continue;
        }
        if (!after_dash and std.mem.eql(u8, arg, "--tags")) {
            tags_only = true;
            continue;
        }
        if (!after_dash and std.mem.eql(u8, arg, "--symref")) {
            show_symref = true;
            continue;
        }
        try pos.append(allocator, arg);
    }
    if (pos.items.len == 0) return false;
    const rewritten = try rewriteUrlInsteadOf(allocator, invocation, pos.items[0]);
    defer allocator.free(rewritten);
    if (!std.mem.startsWith(u8, rewritten, "http://") and !std.mem.startsWith(u8, rewritten, "https://")) {
        return false;
    }
    const patterns: []const []const u8 = if (pos.items.len > 1) pos.items[1..] else &.{};
    try transport.lsRemoteUrlWithSymref(allocator, io, rewritten, heads_only, tags_only, show_symref, patterns, output);
    return true;
}

pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    invocation: cli.Invocation,
    output: *std.Io.Writer,
    gc_worker: ?transport.GcWorkerOptions,
) !u8 {
    if (invocation.command == .version) {
        try output.writeAll("git version 2.47.0 (ugit " ++ update.current_version ++ ")\n");
        return 0;
    }
    if (invocation.command == .help) {
        try cli.writeHelp(update.current_version, output);
        return 0;
    }
    if (invocation.command == .schema) {
        try cli.writeSchema(update.current_version, output);
        return 0;
    }
    if (invocation.command == .update or invocation.command == .upgrade) {
        return update.run(allocator, io, invocation.args, invocation.github_token_env, output);
    }
    if (invocation.command == .init) return initCommand(allocator, io, invocation);
    if (invocation.command == .clone) return clone(allocator, io, invocation);
    if (invocation.command == .ls_remote) {
        if (try tryStandaloneLsRemote(allocator, io, invocation, output)) return 0;
    }
    const repo = try Repo.openWithOptions(allocator, io, invocation.directory, .{
        .git_dir_env = invocation.git_dir_env,
        .index_file_env = invocation.index_file_env,
        .object_dir_env = invocation.object_dir_env,
        .alt_object_dirs_env = invocation.alt_object_dirs_env,
        .ceiling_dirs_env = invocation.ceiling_dirs_env,
    });
    defer repo.close();
    switch (invocation.command) {
        .version, .help, .schema, .update, .upgrade, .init => unreachable,
        .rev_parse => return try revParseCommand(repo, invocation.args, output),
        .remote => {
            const config = try repo.read("config");
            defer allocator.free(config);
            if (invocation.args.len == 0) {
                var lines = std.mem.splitScalar(u8, config, '\n');
                while (lines.next()) |line| {
                    const trimmed = std.mem.trim(u8, line, " \t\r");
                    if (std.mem.startsWith(u8, trimmed, "[remote \"") and std.mem.endsWith(u8, trimmed, "\"]")) {
                        try output.print("{s}\n", .{trimmed[9 .. trimmed.len - 2]});
                    }
                }
            } else if (invocation.args.len == 1 and (std.mem.eql(u8, invocation.args[0], "-v") or std.mem.eql(u8, invocation.args[0], "--verbose"))) {
                try listRemotesVerbose(allocator, config, output);
            } else if (std.mem.eql(u8, invocation.args[0], "get-url")) {
                const is_push = invocation.args.len == 3 and std.mem.eql(u8, invocation.args[1], "--push");
                const remote_name = if (is_push) invocation.args[2] else invocation.args[1];
                var section_buf: [4096]u8 = undefined;
                const section = std.mem.print(&section_buf, "remote \"{s}\"", .{remote_name}) catch return error.UnknownRemote;
                const value = if (is_push)
                    (config_file.value(config, section, "pushurl") orelse config_file.value(config, section, "url"))
                else
                    config_file.value(config, section, "url");
                const resolved = value orelse return error.UnknownRemote;
                try output.print("{s}\n", .{resolved});
            } else {
                try setRemoteUrl(repo, invocation.args[1], invocation.args[2]);
            }
        },
        .cat_file => {
            if (std.mem.eql(u8, invocation.args[0], "--batch-check=%(objecttype)")) {
                try catFileBatch(repo, .check_type, output);
            } else if (std.mem.eql(u8, invocation.args[0], "--batch-check=%(objectname)")) {
                try catFileBatch(repo, .check_name, output);
            } else if (std.mem.eql(u8, invocation.args[0], "--batch")) {
                try catFileBatch(repo, .full_batch, output);
            } else if (std.mem.eql(u8, invocation.args[0], "-t")) {
                const oid = try graph.resolveRev(repo, invocation.args[1]);
                const kind = try repo.objectType(oid);
                try output.print("{s}\n", .{@tagName(kind)});
            } else if (std.mem.eql(u8, invocation.args[0], "-s")) {
                const oid = try graph.resolveRev(repo, invocation.args[1]);
                const obj = try repo.object(oid);
                defer allocator.free(obj.data);
                try output.print("{d}\n", .{obj.data.len});
            } else if (std.mem.eql(u8, invocation.args[0], "-p")) {
                const oid = try graph.resolveRev(repo, invocation.args[1]);
                const obj = try repo.object(oid);
                defer allocator.free(obj.data);
                switch (obj.kind) {
                    .blob, .commit, .tag => try output.writeAll(obj.data),
                    .tree => try writePrettyTree(obj.data, output),
                }
            } else {
                _ = try graph.peel(repo, try graph.resolveRev(repo, invocation.args[1]));
            }
        },
        .merge_base => {
            if (invocation.args.len == 4 and std.mem.eql(u8, invocation.args[0], "--is-ancestor") and std.mem.eql(u8, invocation.args[1], "--")) {
                return if (try graph.contains(repo, try graph.resolveRev(repo, invocation.args[2]), try graph.resolveRev(repo, invocation.args[3]))) 0 else 1;
            }
            if (invocation.args.len == 3) {
                return if (try graph.contains(repo, try graph.resolveRev(repo, invocation.args[1]), try graph.resolveRev(repo, invocation.args[2]))) 0 else 1;
            }
            const left = try graph.resolveRev(repo, invocation.args[0]);
            const right = try graph.resolveRev(repo, invocation.args[1]);
            const base = try graph.mergeBase(repo, left, right) orelse return 1;
            try output.print("{s}\n", .{objects.formatOid(base)});
        },
        .rev_list => {
            if (invocation.args.len == 2 and std.mem.eql(u8, invocation.args[0], "--tags")) {
                try latestTaggedCommit(repo, output);
                return 0;
            }
            if (invocation.args.len == 3 and std.mem.eql(u8, invocation.args[1], "--not") and std.mem.eql(u8, invocation.args[2], "--remotes")) {
                try revListNotRemotes(repo, invocation.args[0], output);
                return 0;
            }
            var parents_mode = false;
            var left_right = false;
            var expression: []const u8 = "HEAD";
            var after_eoo = false;
            for (invocation.args) |arg| {
                if (after_eoo) {
                    expression = arg;
                    continue;
                }
                if (std.mem.eql(u8, arg, "--end-of-options")) {
                    after_eoo = true;
                    continue;
                }
                if (std.mem.eql(u8, arg, "--parents")) {
                    parents_mode = true;
                } else if (std.mem.eql(u8, arg, "--left-right")) {
                    left_right = true;
                } else if (!std.mem.startsWith(u8, arg, "--")) {
                    expression = arg;
                }
            }
            if (parents_mode) {
                const oid = try graph.peel(repo, try graph.resolveRev(repo, expression));
                var header: graph.CommitHeader = undefined;
                _ = try graph.peelCommitHeader(repo, oid, &header);
                try output.print("{s}", .{objects.formatOid(oid)});
                for (header.parents[0..header.parent_count]) |parent| {
                    try output.print(" {s}", .{objects.formatOid(parent)});
                }
                try output.writeByte('\n');
                return 0;
            }
            if (left_right) {
                const dots = std.mem.find(u8, expression, "...") orelse return error.InvalidArguments;
                const left_spec = if (dots == 0) "HEAD" else expression[0..dots];
                const right_spec = if (dots + 3 >= expression.len) "HEAD" else expression[dots + 3 ..];
                const counts = try graph.aheadBehind(repo, try graph.resolveRev(repo, left_spec), try graph.resolveRev(repo, right_spec));
                try output.print("{d}\t{d}\n", .{ counts.ahead, counts.behind });
                return 0;
            }
            const count = if (std.mem.find(u8, expression, "..")) |dots|
                try graph.differenceCount(repo, try graph.resolveRev(repo, expression[0..dots]), try graph.resolveRev(repo, expression[dots + 2 ..]))
            else
                try graph.differenceCount(repo, null, try graph.resolveRev(repo, expression));
            try output.print("{d}\n", .{count});
        },
        .branch => try branchCommand(repo, invocation.args, output),
        .status => {
            var show_branch = false;
            var show_ignored = false;
            var porcelain_v2 = false;
            var nul_terminated = false;
            var ahead_behind = true;
            var untracked_mode: enum { normal, all, no } = .normal;
            var pathspec_args: []const []const u8 = &.{};
            for (invocation.args, 0..) |arg, i| {
                if (std.mem.eql(u8, arg, "--")) {
                    pathspec_args = invocation.args[i + 1 ..];
                    break;
                }
                if (std.mem.eql(u8, arg, "-b") or std.mem.eql(u8, arg, "--branch")) {
                    show_branch = true;
                } else if (std.mem.eql(u8, arg, "--ignored")) {
                    show_ignored = true;
                } else if (std.mem.eql(u8, arg, "--porcelain=v2")) {
                    porcelain_v2 = true;
                } else if (std.mem.eql(u8, arg, "-z")) {
                    nul_terminated = true;
                } else if (std.mem.eql(u8, arg, "--ahead-behind")) {
                    ahead_behind = true;
                } else if (std.mem.eql(u8, arg, "--no-ahead-behind")) {
                    ahead_behind = false;
                } else if (std.mem.eql(u8, arg, "--untracked-files=all")) {
                    untracked_mode = .all;
                } else if (std.mem.eql(u8, arg, "--untracked-files=no")) {
                    untracked_mode = .no;
                } else if (std.mem.eql(u8, arg, "--untracked-files=normal")) {
                    untracked_mode = .normal;
                }
            }
            const pathspecs = try diff.Pathspecs.parseWithLiteral(pathspec_args, invocation.literal_pathspecs);
            const idx = worktree.indexBorrowed(repo) catch |err| switch (err) {
                error.FileNotFound => worktree.BorrowedIndex{ .backing = &.{}, .entries = &.{}, .mtime_ns = 0, .root_tree_oid = null },
                else => return err,
            };
            defer idx.deinit(repo.allocator);
            const entries = idx.entries;
            ensureSorted(entries);
            const maybe_head_oid: ?objects.Oid = repo.resolve("HEAD") catch |err| switch (err) {
                error.UnknownRef => null,
                else => return err,
            };
            if (show_branch) {
                const current = try repo.head();
                defer if (current) |name| allocator.free(name);
                if (porcelain_v2) {
                    try branchStatusV2(repo, current, maybe_head_oid, ahead_behind, nul_terminated, output);
                } else if (maybe_head_oid) |head_oid| {
                    try branchStatusWithSep(repo, current, head_oid, nul_terminated, output);
                } else {
                    const bname = current orelse "HEAD";
                    const sep: u8 = if (nul_terminated) 0 else '\n';
                    try output.print("## No commits yet on {s}{c}", .{ bname, sep });
                }
            }
            var head_tree_oid: ?objects.Oid = null;
            if (maybe_head_oid) |head_oid| {
                var head_header: graph.CommitHeader = undefined;
                _ = try graph.peelCommitHeader(repo, head_oid, &head_header);
                head_tree_oid = head_header.tree;
            }
            var has_unmerged = false;
            for (entries) |entry| {
                if (entry.stage != 0) {
                    has_unmerged = true;
                    break;
                }
            }
            const head_matches_index = if (!has_unmerged) blk: {
                const ht = head_tree_oid orelse break :blk false;
                const root_oid = idx.root_tree_oid orelse break :blk false;
                break :blk std.mem.eql(u8, &root_oid, &ht);
            } else false;

            const wt_status = try allocator.alloc(u8, entries.len);
            defer allocator.free(wt_status);
            @memset(wt_status, 'D');

            var ignored_paths: std.ArrayList([]u8) = .empty;
            defer {
                for (ignored_paths.items) |path| allocator.free(path);
                ignored_paths.deinit(allocator);
            }
            var untracked: std.ArrayList([]u8) = .empty;
            defer {
                for (untracked.items) |path| allocator.free(path);
                untracked.deinit(allocator);
            }

            if (untracked_mode == .no and !show_ignored) {
                const Scanner = worktree.TrackedScanner(diff.Pathspecs);
                if (entries.len >= 4096) {
                    const mid = entries.len / 2;
                    var bg = io.async(Scanner.scanRange, .{ repo, entries[mid..], wt_status[mid..], idx.mtime_ns, &pathspecs });
                    const main_res = Scanner.scanRange(repo, entries[0..mid], wt_status[0..mid], idx.mtime_ns, &pathspecs);
                    const bg_res = bg.await(io);
                    try main_res;
                    try bg_res;
                } else {
                    try Scanner.scanRange(repo, entries, wt_status, idx.mtime_ns, &pathspecs);
                }
            } else {
                var matcher = try ignore.Matcher.initWithExcludes(repo, invocation.excludes_file);
                defer matcher.deinit();

                const root_dir = try repo.dir.openDir(io, ".", .{ .iterate = true });
                defer root_dir.close(io);
                if (entries.len < 4096) {
                    const stack = try allocator.alloc(StatusWalkFrame, max_status_walk_depth);
                    defer allocator.free(stack);
                    var path_buf: [4096]u8 = @splat(0);
                    var visited: usize = 0;
                    try walkStatusSubtree(
                        allocator,
                        io,
                        stack,
                        &path_buf,
                        root_dir,
                        "",
                        0,
                        entries.len,
                        entries,
                        idx.mtime_ns,
                        &pathspecs,
                        show_ignored,
                        &matcher,
                        wt_status,
                        &ignored_paths,
                        &untracked,
                        &visited,
                    );
                } else {
                    var top_dirs: std.ArrayList(TopDirTask) = .empty;
                    defer {
                        for (top_dirs.items) |task| allocator.free(task.name);
                        top_dirs.deinit(allocator);
                    }
                    var root_iter = root_dir.iterateAssumeFirstIteration();
                    var visited: usize = 0;
                    while (try root_iter.next(io)) |dir_entry| {
                        visited += 1;
                        if (visited > worktree.max_entries) return error.TooManyFiles;
                        if (std.ascii.eqlIgnoreCase(dir_entry.name, ".git")) continue;
                        var cached_stat: ?FastStat = null;
                        var kind = dir_entry.kind;
                        if (kind == .unknown) {
                            const st = try statFastInDir(io, root_dir, dir_entry.name) orelse continue;
                            cached_stat = st;
                            kind = st.kind;
                        }
                        if (kind == .directory) {
                            if (gitlinkIndex(entries, dir_entry.name)) |index| {
                                const unchanged = try worktree.gitlinkMatches(allocator, io, root_dir, dir_entry.name, entries[index]);
                                wt_status[index] = if (unchanged) ' ' else 'M';
                                continue;
                            }
                            const sub_range = dirEntryRangeSuffix(entries, 0, entries.len, dir_entry.name, 0);
                            var should_descend = false;
                            if (sub_range.end > sub_range.start) {
                                should_descend = true;
                            } else if (isTracked(entries, dir_entry.name)) {
                                should_descend = true;
                            } else if (try isIgnoredWithAncestors(&matcher, dir_entry.name, true)) {
                                if (show_ignored and (pathspecs.len == 0 or try pathspecs.matches(dir_entry.name))) {
                                    if (ignored_paths.items.len >= worktree.max_entries) return error.TooManyFiles;
                                    try ignored_paths.ensureUnusedCapacity(allocator, 1);
                                    const path = try allocator.print("{s}/", .{dir_entry.name});
                                    ignored_paths.appendAssumeCapacity(path);
                                }
                            } else {
                                const collapse_dir = untracked_mode != .all and (pathspecs.len == 0 or try pathspecs.matches(dir_entry.name));
                                if (collapse_dir) {
                                    if (try hasUntrackedFile(io, allocator, root_dir, dir_entry.name, &matcher, &pathspecs, dir_entry.name)) {
                                        if (untracked.items.len >= worktree.max_entries) return error.TooManyFiles;
                                        try untracked.ensureUnusedCapacity(allocator, 1);
                                        const path = try allocator.print("{s}/", .{dir_entry.name});
                                        untracked.appendAssumeCapacity(path);
                                    } else if (show_ignored) {
                                        should_descend = true;
                                    }
                                } else {
                                    should_descend = true;
                                }
                            }
                            if (should_descend) {
                                if (top_dirs.items.len >= worktree.max_entries) return error.TooManyFiles;
                                try top_dirs.ensureUnusedCapacity(allocator, 1);
                                const owned_name = try allocator.dupe(u8, dir_entry.name);
                                top_dirs.appendAssumeCapacity(.{
                                    .name = owned_name,
                                    .slice_start = sub_range.start,
                                    .slice_end = sub_range.end,
                                });
                            }
                        } else {
                            const suffix_key: SuffixKey = .{ .name = dir_entry.name, .offset = 0 };
                            const local_idx = std.sort.lowerBound(worktree.Entry, entries, suffix_key, compareSuffixToEntry);
                            if (local_idx < entries.len and eqlFast(entries[local_idx].path, dir_entry.name)) {
                                if (pathspecs.len == 0 or try pathspecs.matches(dir_entry.name)) {
                                    try inspectTrackedInDir(
                                        io,
                                        root_dir,
                                        dir_entry.name,
                                        cached_stat,
                                        entries,
                                        local_idx,
                                        entries.len,
                                        0,
                                        dir_entry.name.len,
                                        idx.mtime_ns,
                                        wt_status,
                                    );
                                }
                                continue;
                            }
                            if (try isIgnoredWithAncestors(&matcher, dir_entry.name, false)) {
                                if (show_ignored and (pathspecs.len == 0 or try pathspecs.matches(dir_entry.name))) {
                                    if (ignored_paths.items.len >= worktree.max_entries) return error.TooManyFiles;
                                    try ignored_paths.ensureUnusedCapacity(allocator, 1);
                                    const path = try allocator.dupe(u8, dir_entry.name);
                                    ignored_paths.appendAssumeCapacity(path);
                                }
                                continue;
                            }
                            if (pathspecs.len > 0 and !try pathspecs.matches(dir_entry.name)) continue;
                            if (untracked.items.len >= worktree.max_entries) return error.TooManyFiles;
                            try untracked.ensureUnusedCapacity(allocator, 1);
                            const path = try allocator.dupe(u8, dir_entry.name);
                            untracked.appendAssumeCapacity(path);
                        }
                    }

                    std.mem.sort(TopDirTask, top_dirs.items, {}, struct {
                        fn greater(_: void, a: TopDirTask, b: TopDirTask) bool {
                            return (a.slice_end - a.slice_start) > (b.slice_end - b.slice_start);
                        }
                    }.greater);

                    var ctx: StatusWorkContext = .{
                        .allocator = allocator,
                        .io = io,
                        .root_dir = root_dir,
                        .entries = entries,
                        .index_mtime_ns = idx.mtime_ns,
                        .pathspecs = &pathspecs,
                        .show_ignored = show_ignored,
                        .wt_status = wt_status,
                        .tasks = top_dirs.items,
                        .next_task = std.atomic.Value(usize).init(0),
                    };

                    var main_state: StatusWorkerState = .{
                        .matcher = &matcher,
                        .ignored_paths = &ignored_paths,
                        .untracked = &untracked,
                        .visited = visited,
                    };

                    if (top_dirs.items.len >= 2) {
                        var worker_matcher = try ignore.Matcher.initWithExcludes(repo, invocation.excludes_file);
                        defer worker_matcher.deinit();
                        var worker_ignored: std.ArrayList([]u8) = .empty;
                        defer {
                            for (worker_ignored.items) |path| allocator.free(path);
                            worker_ignored.deinit(allocator);
                        }
                        var worker_untracked: std.ArrayList([]u8) = .empty;
                        defer {
                            for (worker_untracked.items) |path| allocator.free(path);
                            worker_untracked.deinit(allocator);
                        }
                        var worker_state: StatusWorkerState = .{
                            .matcher = &worker_matcher,
                            .ignored_paths = &worker_ignored,
                            .untracked = &worker_untracked,
                            .visited = 0,
                        };

                        var worker = io.async(statusWorkerRun, .{ &ctx, &worker_state });
                        const main_res = statusWorkerRun(&ctx, &main_state);
                        const worker_res = worker.await(io);
                        try main_res;
                        try worker_res;
                        if (try std.math.add(usize, main_state.visited, worker_state.visited) > worktree.max_entries) {
                            return error.TooManyFiles;
                        }
                        try ignored_paths.ensureUnusedCapacity(allocator, worker_ignored.items.len);
                        for (worker_ignored.items) |path| {
                            ignored_paths.appendAssumeCapacity(path);
                        }
                        worker_ignored.clearRetainingCapacity();

                        try untracked.ensureUnusedCapacity(allocator, worker_untracked.items.len);
                        for (worker_untracked.items) |path| {
                            untracked.appendAssumeCapacity(path);
                        }
                        worker_untracked.clearRetainingCapacity();
                    } else {
                        try statusWorkerRun(&ctx, &main_state);
                    }
                }

                if (untracked_mode == .all and untracked.items.len > 0) {
                    try expandUntrackedDirs(allocator, io, root_dir, &matcher, &pathspecs, &untracked);
                }
            }
            for (entries, wt_status) |entry, *marker| {
                if (entry.ignoresWorktree()) marker.* = ' ';
            }

            var fast_out: worktree.FastOut = .{ .writer = output };
            const zero_oid: objects.Oid = @splat(0);
            if (head_matches_index) {
                for (entries, 0..) |entry, ei| {
                    if (pathspecs.len > 0 and !try pathspecs.matches(entry.path)) continue;
                    const marker = wt_status[ei];
                    if (marker != ' ') {
                        try emitStatusEntry(
                            &fast_out,
                            porcelain_v2,
                            nul_terminated,
                            invocation.quote_path,
                            ' ',
                            marker,
                            entry.mode,
                            entry.mode,
                            if (marker == 'D') 0 else entry.mode,
                            entry.oid,
                            entry.oid,
                            entry.path,
                        );
                    }
                }
            } else if (head_tree_oid) |ht| {
                var head_iter = try worktree.TreeIter.initTree(repo, ht);
                defer head_iter.deinit();
                var head_cur = try head_iter.next();
                var ei: usize = 0;
                while (ei < entries.len or head_cur != null) {
                    const cmp: std.math.Order = if (head_cur) |he|
                        (if (ei == entries.len) .gt else orderFast(entries[ei].path, he.path))
                    else
                        .lt;

                    // Emit unmerged conflict group (stages 1/2/3) before normal entry handling.
                    if (cmp != .gt and ei < entries.len and entries[ei].stage != 0) {
                        const conflict_path = entries[ei].path;
                        var m1: u32 = 0;
                        var m2: u32 = 0;
                        var m3: u32 = 0;
                        var h1: objects.Oid = zero_oid;
                        var h2: objects.Oid = zero_oid;
                        var h3: objects.Oid = zero_oid;
                        var has1 = false;
                        var has2 = false;
                        var has3 = false;
                        var wt_mode: u32 = 0;
                        while (ei < entries.len and eqlFast(entries[ei].path, conflict_path)) : (ei += 1) {
                            const ce = entries[ei];
                            if (wt_status[ei] != 'D' and wt_mode == 0) wt_mode = ce.mode;
                            switch (ce.stage) {
                                1 => {
                                    has1 = true;
                                    m1 = ce.mode;
                                    h1 = ce.oid;
                                },
                                2 => {
                                    has2 = true;
                                    m2 = ce.mode;
                                    h2 = ce.oid;
                                },
                                3 => {
                                    has3 = true;
                                    m3 = ce.mode;
                                    h3 = ce.oid;
                                },
                                0 => {},
                            }
                        }
                        if (cmp == .eq) head_cur = try head_iter.next();
                        if (pathspecs.len > 0 and !try pathspecs.matches(conflict_path)) continue;
                        const xy: [2]u8 = if (has1 and has2 and has3)
                            .{ 'U', 'U' }
                        else if (!has1 and has2 and has3)
                            .{ 'A', 'A' }
                        else if (has1 and !has2 and !has3)
                            .{ 'D', 'D' }
                        else if (!has1 and has2 and !has3)
                            .{ 'A', 'U' }
                        else if (!has1 and !has2 and has3)
                            .{ 'U', 'A' }
                        else if (has1 and has2 and !has3)
                            .{ 'U', 'D' }
                        else
                            .{ 'D', 'U' };
                        if (porcelain_v2) {
                            try fast_out.flush();
                            try output.print("u {s} N... {o:0>6} {o:0>6} {o:0>6} {o:0>6} {s} {s} {s} ", .{
                                &xy,
                                m1,
                                m2,
                                m3,
                                wt_mode,
                                objects.formatOid(h1),
                                objects.formatOid(h2),
                                objects.formatOid(h3),
                            });
                            if (nul_terminated) {
                                try output.writeAll(conflict_path);
                                try output.writeByte(0);
                            } else {
                                try writePath(output, conflict_path, invocation.quote_path);
                                try output.writeByte('\n');
                            }
                        } else {
                            try emitStatusEntry(
                                &fast_out,
                                false,
                                nul_terminated,
                                invocation.quote_path,
                                xy[0],
                                xy[1],
                                m1,
                                m2,
                                wt_mode,
                                h1,
                                h2,
                                conflict_path,
                            );
                        }
                        continue;
                    }

                    switch (cmp) {
                        .lt => {
                            const entry = entries[ei];
                            const marker = wt_status[ei];
                            ei += 1;
                            if (pathspecs.len > 0 and !try pathspecs.matches(entry.path)) continue;
                            try emitStatusEntry(
                                &fast_out,
                                porcelain_v2,
                                nul_terminated,
                                invocation.quote_path,
                                'A',
                                marker,
                                0,
                                entry.mode,
                                if (marker == 'D') 0 else entry.mode,
                                zero_oid,
                                entry.oid,
                                entry.path,
                            );
                        },
                        .gt => {
                            const head_entry = head_cur orelse break;
                            if (pathspecs.len == 0 or try pathspecs.matches(head_entry.path)) {
                                try emitStatusEntry(
                                    &fast_out,
                                    porcelain_v2,
                                    nul_terminated,
                                    invocation.quote_path,
                                    'D',
                                    ' ',
                                    head_entry.mode,
                                    0,
                                    0,
                                    head_entry.oid,
                                    zero_oid,
                                    head_entry.path,
                                );
                            }
                            head_cur = try head_iter.next();
                        },
                        .eq => {
                            const entry = entries[ei];
                            const marker = wt_status[ei];
                            const head_entry = head_cur orelse break;
                            ei += 1;
                            if (pathspecs.len == 0 or try pathspecs.matches(entry.path)) {
                                const stage_marker: u8 = if (oidEql(entry.oid, head_entry.oid) and entry.mode == head_entry.mode) ' ' else 'M';
                                if (marker != ' ' or stage_marker != ' ') {
                                    try emitStatusEntry(
                                        &fast_out,
                                        porcelain_v2,
                                        nul_terminated,
                                        invocation.quote_path,
                                        stage_marker,
                                        marker,
                                        head_entry.mode,
                                        entry.mode,
                                        if (marker == 'D') 0 else entry.mode,
                                        head_entry.oid,
                                        entry.oid,
                                        entry.path,
                                    );
                                }
                            }
                            head_cur = try head_iter.next();
                        },
                    }
                }
            } else {
                // Unborn HEAD: every index entry is staged as 'A'.
                for (entries, 0..) |entry, ei| {
                    if (pathspecs.len > 0 and !try pathspecs.matches(entry.path)) continue;
                    const marker = wt_status[ei];
                    try emitStatusEntry(
                        &fast_out,
                        porcelain_v2,
                        nul_terminated,
                        invocation.quote_path,
                        'A',
                        marker,
                        0,
                        entry.mode,
                        if (marker == 'D') 0 else entry.mode,
                        zero_oid,
                        entry.oid,
                        entry.path,
                    );
                }
            }
            try fast_out.flush();

            const Order = struct {
                fn less(_: void, a: []const u8, b: []const u8) bool {
                    return std.mem.order(u8, a, b) == .lt;
                }
            };
            if (untracked_mode != .no) {
                std.mem.sort([]u8, untracked.items, {}, Order.less);
                for (untracked.items) |path| {
                    try output.writeAll(if (porcelain_v2) "? " else "?? ");
                    if (nul_terminated) {
                        try output.writeAll(path);
                        try output.writeByte(0);
                    } else {
                        try writePath(output, path, invocation.quote_path);
                        try output.writeByte('\n');
                    }
                }
            }
            if (show_ignored) {
                std.mem.sort([]u8, ignored_paths.items, {}, Order.less);
                for (ignored_paths.items) |path| {
                    try output.writeAll(if (porcelain_v2) "! " else "!! ");
                    if (nul_terminated) {
                        try output.writeAll(path);
                        try output.writeByte(0);
                    } else {
                        try writePath(output, path, invocation.quote_path);
                        try output.writeByte('\n');
                    }
                }
            }
        },
        .fetch => try fetchCommand(repo, invocation, output),
        .reset => try resetCommand(repo, invocation.args),
        .checkout => try checkoutCommand(repo, invocation.args),
        .describe => try display.describe(repo, invocation.args, output),
        .log => try display.log(repo, invocation.args, invocation.quote_path, output),
        .for_each_ref => try display.tags(repo, invocation.args, output),
        .config => return try configCommand(repo, invocation, output),
        .clean => try cleanCommand(repo, invocation.args),
        .pull => return try pullCommand(repo, invocation),
        .clone => return error.InvalidArguments,
        .fsck => try fsck(repo),
        .diff => return try diffCommand(repo, invocation, output),
        .show => {
            var rev_arg: ?[]const u8 = null;
            var pathspec_args: []const []const u8 = &.{};
            var has_stat = false;
            var has_patch = false;
            var has_pretty_tformat = false;
            var has_format_empty = false;
            var has_name_status = false;
            var nul_terminated = false;
            var filter_renames = false;
            var detect_renames = false;
            var ignore_all_space = false;
            for (invocation.args, 0..) |arg, i| {
                if (std.mem.eql(u8, arg, "--")) {
                    pathspec_args = invocation.args[i + 1 ..];
                    break;
                }
                if (std.mem.eql(u8, arg, "--stat")) {
                    has_stat = true;
                } else if (std.mem.eql(u8, arg, "--patch")) {
                    has_patch = true;
                } else if (std.mem.eql(u8, arg, "--pretty=tformat:%h %ad %s")) {
                    has_pretty_tformat = true;
                } else if (std.mem.eql(u8, arg, "--format=")) {
                    has_format_empty = true;
                } else if (std.mem.eql(u8, arg, "--name-status")) {
                    has_name_status = true;
                } else if (std.mem.eql(u8, arg, "-z")) {
                    nul_terminated = true;
                } else if (std.mem.eql(u8, arg, "--diff-filter=R")) {
                    filter_renames = true;
                    detect_renames = true;
                } else if (std.mem.eql(u8, arg, "-M")) {
                    detect_renames = true;
                } else if (std.mem.eql(u8, arg, "-w")) {
                    ignore_all_space = true;
                } else if (arg[0] != '-') {
                    rev_arg = arg;
                }
            }
            const opts: diff.ShowOptions = .{
                .stat = has_stat,
                .patch = has_patch or (!has_stat and !has_name_status),
                .pretty_tformat_short_iso = has_pretty_tformat,
                .format_empty = has_format_empty,
                .name_status = has_name_status,
                .nul_terminated = nul_terminated,
                .filter_renames_only = filter_renames,
                .detect_renames = detect_renames,
                .ignore_all_space = ignore_all_space,
                .quote_path = invocation.quote_path,
            };
            const pathspecs = try diff.Pathspecs.parseWithLiteral(pathspec_args, invocation.literal_pathspecs);
            diff.runShow(repo, rev_arg, &pathspecs, opts, output) catch |err| {
                if (err == error.FileNotFound or err == error.UnknownObject) {
                    if (rev_arg) |ra| {
                        if (std.mem.findScalar(u8, ra, ':')) |colon| {
                            const rev_part = ra[0..colon];
                            const path_part = ra[colon + 1 ..];
                            std.debug.print("fatal: path '{s}' does not exist in '{s}'\n", .{ path_part, rev_part });
                            return 128;
                        }
                    }
                }
                return err;
            };
        },
        .blame => {
            var rev_arg: ?[]const u8 = null;
            var path: []const u8 = "";
            var start_line: usize = 0;
            var end_line: usize = 0;
            var saw_dash_dash = false;
            var pos_count: usize = 0;
            var pos_args: [2][]const u8 = .{ "", "" };
            var i: usize = 0;
            while (i < invocation.args.len) : (i += 1) {
                const arg = invocation.args[i];
                if (std.mem.eql(u8, arg, "--")) {
                    saw_dash_dash = true;
                    if (i + 1 >= invocation.args.len) return error.InvalidArguments;
                    path = invocation.args[i + 1];
                    break;
                }
                if (std.mem.eql(u8, arg, "-L")) {
                    if (i + 1 >= invocation.args.len) return error.InvalidArguments;
                    const range = invocation.args[i + 1];
                    const comma = std.mem.findScalar(u8, range, ',') orelse return error.InvalidArguments;
                    start_line = try std.fmt.parseInt(usize, range[0..comma], 10);
                    end_line = try std.fmt.parseInt(usize, range[comma + 1 ..], 10);
                    if (start_line == 0 or end_line < start_line) return error.InvalidArguments;
                    i += 1;
                    continue;
                }
                if (pos_count < 2) {
                    pos_args[pos_count] = arg;
                    pos_count += 1;
                }
            }
            if (saw_dash_dash) {
                if (pos_count == 1) rev_arg = pos_args[0];
            } else {
                if (pos_count == 1) {
                    path = pos_args[0];
                } else if (pos_count == 2) {
                    rev_arg = pos_args[0];
                    path = pos_args[1];
                } else {
                    return error.InvalidArguments;
                }
            }
            try diff.runBlame(repo, rev_arg, path, start_line, end_line, output);
        },
        .ls_files => try lsFilesCommand(repo, invocation, output),
        .show_ref => return showRefCommand(repo, try cli.parseShowRef(invocation.args), output) catch |err| switch (err) {
            error.BadShowRefObject => 128,
            else => return err,
        },
        .tag => try tagCommand(repo, invocation.args, output),
        .ls_tree => try lsTreeCommand(repo, invocation, output),
        .hash_object => try hashObjectCommand(repo, invocation.args, output),
        .@"switch" => try switchCommand(repo, invocation.args),
        .merge => return try mergeCommand(repo, invocation.args),
        .symbolic_ref => return try symbolicRefCommand(repo, invocation.args, output),
        .check_ref_format => {
            if (invocation.args.len == 1) {
                return if (Repo.validRef(invocation.args[0])) 0 else 1;
            }
            const name = invocation.args[1];
            if (name[0] == '-') return error.InvalidRef;
            var ref_buf: [4096]u8 = undefined;
            const full = std.mem.print(&ref_buf, "refs/heads/{s}", .{name}) catch return error.InvalidRef;
            if (!Repo.validRef(full)) return error.InvalidRef;
            try output.print("{s}\n", .{name});
            return 0;
        },
        .update_ref => try updateRefCommand(repo, invocation.args),
        .write_tree => {
            const oid = try stage.writeTree(repo);
            try output.print("{s}\n", .{objects.formatOid(oid)});
        },
        .read_tree => try readTreeCommand(repo, invocation.args),
        .add => try addCommand(repo, invocation.args),
        .commit => try commitCommand(repo, invocation.args),
        .restore => try restoreCommand(repo, invocation.args),
        .worktree => try worktreeCommand(repo, invocation.args, output),
        .rebase => try merge.abortRebase(repo),
        .cherry_pick => {
            const outcome = try merge.cherryPick(repo, invocation.args[0]);
            return if (outcome == .conflicted) 1 else 0;
        },
        .ls_remote => try lsRemoteCommand(repo, invocation, output),
        .push => try pushCommand(repo, invocation),
        .check_ignore => return try checkIgnoreCommand(repo, invocation, output),
        .check_attr => try checkAttrCommand(repo, invocation, output),
        .rm => try rmCommand(repo, invocation.args),
        .mv => try mvCommand(repo, invocation.args),
        .update_index => try updateIndexCommand(repo, invocation.args),
        .stash => try stashCommand(repo, invocation.args, output),
        .gc => try autoGcCommand(repo, invocation, gc_worker),
        .submodule => return 0,
    }
    return 0;
}

fn initCommand(allocator: std.mem.Allocator, io: std.Io, invocation: cli.Invocation) !u8 {
    _ = allocator;
    const target_dir = try std.Io.Dir.cwd().openDir(io, invocation.directory, .{});
    defer target_dir.close(io);
    try target_dir.createDirPath(io, ".git/objects");
    try target_dir.createDirPath(io, ".git/refs/heads");
    try target_dir.createDirPath(io, ".git/refs/tags");
    const git_dir = try target_dir.openDir(io, ".git", .{});
    defer git_dir.close(io);
    if (git_dir.statFile(io, "HEAD", .{})) |_| {} else |_| {
        try git_dir.writeFile(io, .{ .sub_path = "HEAD", .data = "ref: refs/heads/main\n" });
    }
    if (git_dir.statFile(io, "config", .{})) |_| {} else |_| {
        try git_dir.writeFile(io, .{
            .sub_path = "config",
            .data = "[core]\n\trepositoryformatversion = 0\n\tfilemode = true\n\tbare = false\n\tlogallrefupdates = true\n",
        });
    }
    return 0;
}

fn clone(allocator: std.mem.Allocator, io: std.Io, invocation: cli.Invocation) !u8 {
    const args = invocation.args;
    var branch_opt: ?[]const u8 = null;
    var no_checkout = false;
    var filter_blob_none = false;
    var pos: [2][]const u8 = @splat("");
    var pos_count: usize = 0;
    var after_dash = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (!after_dash and std.mem.eql(u8, arg, "--")) {
            after_dash = true;
            continue;
        }
        if (!after_dash and (std.mem.eql(u8, arg, "--branch") or std.mem.eql(u8, arg, "-b"))) {
            i += 1;
            branch_opt = args[i];
            continue;
        }
        if (!after_dash and std.mem.eql(u8, arg, "--no-checkout")) {
            no_checkout = true;
            continue;
        }
        if (!after_dash and std.mem.eql(u8, arg, "--filter=blob:none")) {
            filter_blob_none = true;
            continue;
        }
        if (!after_dash and (std.mem.eql(u8, arg, "-q") or std.mem.eql(u8, arg, "--quiet"))) continue;
        if (pos_count >= 2) return error.InvalidArguments;
        pos[pos_count] = arg;
        pos_count += 1;
    }
    if (pos_count != 2) return error.InvalidArguments;
    const url_arg = pos[0];
    const dest_arg = pos[1];
    const fetch_url = try rewriteUrlInsteadOf(allocator, invocation, url_arg);
    defer allocator.free(fetch_url);
    const was_rewritten = !std.mem.eql(u8, fetch_url, url_arg);
    const branch_name = branch_opt orelse "main";
    var branch_buf: [4096]u8 = @splat(0);
    const branch_ref = std.mem.print(&branch_buf, "refs/heads/{s}", .{branch_name}) catch return error.InvalidRef;
    if (!Repo.validRef(branch_ref) or std.mem.findScalar(u8, branch_name, '"') != null) return error.InvalidRef;
    if (!Repo.validPath(branch_name) or std.mem.findScalar(u8, branch_name, '\n') != null) return error.InvalidRef;

    const uri = try std.Uri.parse(fetch_url);
    if (!was_rewritten and (uri.user != null or uri.password != null)) return error.UnsupportedCredentials;
    if (!std.mem.eql(u8, uri.scheme, "http") and !std.mem.eql(u8, uri.scheme, "https")) return error.UnsupportedTransport;
    if (std.mem.findAny(u8, url_arg, "\n\r") != null) return error.InvalidRemote;

    const parent_dir = try std.Io.Dir.cwd().openDir(io, invocation.directory, .{});
    defer parent_dir.close(io);
    try parent_dir.createDir(io, dest_arg, .default_dir);
    const destination = try parent_dir.openDir(io, dest_arg, .{});
    defer destination.close(io);
    try destination.createDirPath(io, ".git/objects");
    try destination.createDirPath(io, ".git/refs/heads");
    try destination.createDirPath(io, ".git/refs/tags");
    const git_dir = try destination.openDir(io, ".git", .{});
    defer git_dir.close(io);

    const config = if (filter_blob_none)
        try allocator.print("[core]\n\trepositoryformatversion = 1\n\tbare = false\n[extensions]\n\tpartialClone = origin\n[remote \"origin\"]\n\turl = {s}\n\tpromisor = true\n\tpartialclonefilter = blob:none\n\tfetch = +refs/heads/*:refs/remotes/origin/*\n[branch \"{s}\"]\n\tremote = origin\n\tmerge = refs/heads/{s}\n", .{ url_arg, branch_name, branch_name })
    else
        try allocator.print("[core]\n\trepositoryformatversion = 0\n\tbare = false\n[remote \"origin\"]\n\turl = {s}\n\tfetch = +refs/heads/*:refs/remotes/origin/*\n[branch \"{s}\"]\n\tremote = origin\n\tmerge = refs/heads/{s}\n", .{ url_arg, branch_name, branch_name });
    defer allocator.free(config);
    try git_dir.writeFile(io, .{ .sub_path = "config", .data = config });
    var head_buf: [4096]u8 = @splat(0);
    const head = std.mem.print(&head_buf, "ref: refs/heads/{s}\n", .{branch_name}) catch return error.InvalidRef;
    try git_dir.writeFile(io, .{ .sub_path = "HEAD", .data = head });
    // misra-lint: allow deprecated_api std.fs.path.isAbsolute is current; this is not deprecated std.Io.Dir.path.
    const path = if (std.fs.path.isAbsolute(dest_arg)) try allocator.dupe(u8, dest_arg) else try allocator.print("{s}/{s}", .{ invocation.directory, dest_arg });
    defer allocator.free(path);
    const repo = try Repo.open(allocator, io, path);
    defer repo.close();
    var remote_head_symref: ?[]u8 = null;
    defer if (remote_head_symref) |s| allocator.free(s);
    try transport.fetchWithOptions(repo, fetch_url, "origin", .{
        .prune = false,
        .head_symref_out = &remote_head_symref,
    });

    const effective_branch: []const u8 = if (branch_opt) |b|
        b
    else if (remote_head_symref) |sym| blk: {
        if (std.mem.startsWith(u8, sym, "refs/heads/")) {
            const short = sym["refs/heads/".len..];
            if (Repo.validRef(sym) and Repo.validPath(short) and std.mem.findAny(u8, short, "\"\r\n") == null) {
                break :blk short;
            }
        }
        break :blk branch_name;
    } else branch_name;

    // Resolve the target branch (or fall back to the first fetched remote head if --branch was omitted).
    var remote_ref_buf: [4096]u8 = @splat(0);
    const remote_ref = std.mem.print(&remote_ref_buf, "origin/{s}", .{effective_branch}) catch return error.InvalidRef;
    const maybe_tip: ?objects.Oid = repo.resolve(remote_ref) catch |err| switch (err) {
        error.UnknownRef => null,
        else => return err,
    };
    if (maybe_tip) |tip| {
        var eff_local_buf: [4096]u8 = @splat(0);
        const eff_local_ref = std.mem.print(&eff_local_buf, "refs/heads/{s}", .{effective_branch}) catch return error.InvalidRef;
        if (!std.mem.eql(u8, effective_branch, branch_name)) {
            var eff_head_buf: [4096]u8 = @splat(0);
            const eff_head = std.mem.print(&eff_head_buf, "ref: {s}\n", .{eff_local_ref}) catch return error.InvalidRef;
            try repo.write("HEAD", eff_head);
            const updated_cfg = if (filter_blob_none)
                try allocator.print("[core]\n\trepositoryformatversion = 1\n\tbare = false\n[extensions]\n\tpartialClone = origin\n[remote \"origin\"]\n\turl = {s}\n\tpromisor = true\n\tpartialclonefilter = blob:none\n\tfetch = +refs/heads/*:refs/remotes/origin/*\n[branch \"{s}\"]\n\tremote = origin\n\tmerge = refs/heads/{s}\n", .{ url_arg, effective_branch, effective_branch })
            else
                try allocator.print("[core]\n\trepositoryformatversion = 0\n\tbare = false\n[remote \"origin\"]\n\turl = {s}\n\tfetch = +refs/heads/*:refs/remotes/origin/*\n[branch \"{s}\"]\n\tremote = origin\n\tmerge = refs/heads/{s}\n", .{ url_arg, effective_branch, effective_branch });
            defer allocator.free(updated_cfg);
            try repo.write("config", updated_cfg);
        }
        var origin_head_buf: [4096]u8 = @splat(0);
        const origin_head_val = std.mem.print(&origin_head_buf, "ref: refs/remotes/origin/{s}\n", .{effective_branch}) catch return error.InvalidRef;
        try repo.write("refs/remotes/origin/HEAD", origin_head_val);
        if (no_checkout) {
            var oid_buf: [41]u8 = undefined;
            try repo.write(eff_local_ref, try std.mem.print(&oid_buf, "{s}\n", .{objects.formatOid(tip)}));
        } else {
            try mutate.reset(repo, tip, true, true);
        }
    } else if (branch_opt == null) {
        const fetched_refs = try repo.refs();
        defer repo.freeRefs(fetched_refs);
        for (fetched_refs) |ref| {
            if (!std.mem.startsWith(u8, ref.name, "refs/remotes/origin/")) continue;
            const short = ref.name["refs/remotes/origin/".len..];
            if (std.mem.eql(u8, short, "HEAD")) continue;
            var local_buf: [4096]u8 = @splat(0);
            const local_ref = std.mem.print(&local_buf, "refs/heads/{s}", .{short}) catch continue;
            var new_head_buf: [4096]u8 = @splat(0);
            const new_head = std.mem.print(&new_head_buf, "ref: {s}\n", .{local_ref}) catch continue;
            try repo.write("HEAD", new_head);
            var origin_head_buf: [4096]u8 = @splat(0);
            const origin_head_val = std.mem.print(&origin_head_buf, "ref: refs/remotes/origin/{s}\n", .{short}) catch continue;
            try repo.write("refs/remotes/origin/HEAD", origin_head_val);
            if (no_checkout) {
                var oid_buf: [41]u8 = undefined;
                try repo.write(local_ref, try std.mem.print(&oid_buf, "{s}\n", .{objects.formatOid(ref.oid)}));
            } else {
                try mutate.reset(repo, ref.oid, true, true);
            }
            break;
        }
    } else {
        return error.UnknownRef;
    }
    return 0;
}

fn matchesConfigRegexp(pattern: []const u8, key: []const u8) bool {
    // Support common Git config regexp patterns used by Paseo (e.g. ^remote\..+\.url$).
    if (std.mem.eql(u8, pattern, "^remote\\..+\\.url$")) {
        return std.mem.startsWith(u8, key, "remote.") and
            std.mem.endsWith(u8, key, ".url") and
            key.len > "remote..url".len;
    }
    const anchored_start = pattern.len > 0 and pattern[0] == '^';
    const anchored_end = pattern.len > 0 and pattern[pattern.len - 1] == '$';
    const core = pattern[if (anchored_start) 1 else 0..if (anchored_end) pattern.len - 1 else pattern.len];
    if (anchored_start and anchored_end) return std.mem.eql(u8, key, core);
    if (anchored_start) return std.mem.startsWith(u8, key, core);
    if (anchored_end) return std.mem.endsWith(u8, key, core);
    return std.mem.find(u8, key, core) != null;
}

fn normalizeConfigKey(buf: []u8, key: []const u8) []const u8 {
    const klen = @min(key.len, buf.len);
    const first_dot = std.mem.findScalar(u8, key[0..klen], '.');
    const last_dot = std.mem.findScalarLast(u8, key[0..klen], '.');
    for (0..klen) |i| {
        const in_sub = if (first_dot) |f| (if (last_dot) |l| f < l and i > f and i < l else false) else false;
        buf[i] = if (in_sub) key[i] else std.ascii.toLower(key[i]);
    }
    return buf[0..klen];
}

fn configKeyEqual(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    const first_a = std.mem.findScalar(u8, a, '.');
    const last_a = std.mem.findScalarLast(u8, a, '.');
    const first_b = std.mem.findScalar(u8, b, '.');
    const last_b = std.mem.findScalarLast(u8, b, '.');
    if (first_a != first_b or last_a != last_b) return false;
    for (a, b, 0..) |ca, cb, i| {
        const in_sub = if (first_a) |f| (if (last_a) |l| f < l and i > f and i < l else false) else false;
        if (in_sub) {
            if (ca != cb) return false;
        } else {
            if (std.ascii.toLower(ca) != std.ascii.toLower(cb)) return false;
        }
    }
    return true;
}

fn appendConfigEntriesFromFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    file_path: []const u8,
    out: *std.ArrayList(config_file.Entry),
) !void {
    if (file_path.len == 0) return;
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, file_path, allocator, .limited(256 * 1024)) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.AccessDenied => return,
        else => return err,
    };
    defer allocator.free(bytes);
    const parsed = try config_file.parseEntries(allocator, bytes);
    errdefer config_file.freeEntries(allocator, parsed);
    try out.ensureUnusedCapacity(allocator, parsed.len);
    for (parsed) |entry| out.appendAssumeCapacity(entry);
    allocator.free(parsed);
}

fn loadAllConfigEntries(
    repo: Repo,
    invocation: cli.Invocation,
    local_config: []const u8,
) ![]config_file.Entry {
    var all: std.ArrayList(config_file.Entry) = .empty;
    errdefer {
        for (all.items) |entry| {
            repo.allocator.free(entry.key);
            repo.allocator.free(entry.value);
        }
        all.deinit(repo.allocator);
    }

    if (!invocation.config_nosystem_env) {
        const sys_path = invocation.config_system_env orelse "/etc/gitconfig";
        try appendConfigEntriesFromFile(repo.allocator, repo.io, sys_path, &all);
    }
    if (invocation.config_global_env) |glob_path| {
        try appendConfigEntriesFromFile(repo.allocator, repo.io, glob_path, &all);
    } else {
        if (invocation.xdg_config_home_env) |xdg| {
            var xdg_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            if (std.mem.print(&xdg_buf, "{s}/git/config", .{xdg})) |p| {
                try appendConfigEntriesFromFile(repo.allocator, repo.io, p, &all);
            } else |_| {}
        }
        if (invocation.home_env) |home| {
            var home_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            if (std.mem.print(&home_buf, "{s}/.gitconfig", .{home})) |p| {
                try appendConfigEntriesFromFile(repo.allocator, repo.io, p, &all);
            } else |_| {}
        }
    }

    const local_entries = try config_file.parseEntries(repo.allocator, local_config);
    errdefer config_file.freeEntries(repo.allocator, local_entries);
    try all.ensureUnusedCapacity(repo.allocator, local_entries.len);
    for (local_entries) |entry| all.appendAssumeCapacity(entry);
    repo.allocator.free(local_entries);

    for (invocation.config_overrides[0..invocation.config_override_count]) |ov| {
        var norm_buf: [cli.max_arg_bytes]u8 = undefined;
        const norm_key = normalizeConfigKey(&norm_buf, ov.key);
        const k_copy = try repo.allocator.dupe(u8, norm_key);
        errdefer repo.allocator.free(k_copy);
        const v_copy = try repo.allocator.dupe(u8, ov.value);
        errdefer repo.allocator.free(v_copy);
        try all.append(repo.allocator, .{ .key = k_copy, .value = v_copy });
    }

    return all.toOwnedSlice(repo.allocator);
}

fn parseGcThreshold(config: []const u8) !?i32 {
    const entry = config_file.lookupScalar(config, "gc", "auto", true) orelse return null;
    return switch (entry) {
        .explicit => |text| try std.fmt.parseInt(i32, text, 10),
        .implicit => error.InvalidConfig,
    };
}

fn gcThresholdFromFile(repo: Repo, file_path: []const u8) !?i32 {
    if (file_path.len == 0) return null;
    const bytes = std.Io.Dir.cwd().readFileAlloc(repo.io, file_path, repo.allocator, .limited(256 * 1024)) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.AccessDenied => return null,
        else => return err,
    };
    defer repo.allocator.free(bytes);
    return parseGcThreshold(bytes);
}

fn gcThreshold(repo: Repo, invocation: cli.Invocation) !i32 {
    var override_index = invocation.config_override_count;
    while (override_index > 0) {
        override_index -= 1;
        const override = invocation.config_overrides[override_index];
        if (std.ascii.eqlIgnoreCase(override.key, "gc.auto")) {
            return std.fmt.parseInt(i32, override.value, 10);
        }
    }
    if (repo.read("config")) |local| {
        defer repo.allocator.free(local);
        if (try parseGcThreshold(local)) |limit| return limit;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }
    if (invocation.config_global_env) |file_path| {
        if (try gcThresholdFromFile(repo, file_path)) |limit| return limit;
    } else {
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        if (invocation.home_env) |home| {
            if (std.mem.print(&path_buffer, "{s}/.gitconfig", .{home})) |path| {
                if (try gcThresholdFromFile(repo, path)) |limit| return limit;
            } else |_| {}
        }
        if (invocation.xdg_config_home_env) |xdg| {
            if (std.mem.print(&path_buffer, "{s}/git/config", .{xdg})) |path| {
                if (try gcThresholdFromFile(repo, path)) |limit| return limit;
            } else |_| {}
        }
    }
    if (!invocation.config_nosystem_env) {
        const file_path = invocation.config_system_env orelse "/etc/gitconfig";
        if (try gcThresholdFromFile(repo, file_path)) |limit| return limit;
    }
    return 6700;
}

fn autoGcCommand(repo: Repo, invocation: cli.Invocation, worker: ?transport.GcWorkerOptions) !void {
    const threshold = try gcThreshold(repo, invocation);
    if (threshold <= 0) return;
    const limit = std.math.cast(usize, threshold) orelse return error.InvalidArguments;
    try transport.autoGc(repo, limit, worker);
}

fn configCommand(repo: Repo, invocation: cli.Invocation, out: *std.Io.Writer) !u8 {
    const args = invocation.args;
    var list_mode = false;
    var show_origin = false;
    var nul_term = false;
    var get_all = false;
    var get_regexp = false;
    var type_bool = false;
    var add_mode = false;
    var get_mode = false;
    var pos_args: [2][]const u8 = @splat("");
    var pos_count: usize = 0;
    var after_dash = false;
    for (args) |arg| {
        if (!after_dash and std.mem.eql(u8, arg, "--")) {
            after_dash = true;
            continue;
        }
        if (after_dash or arg[0] != '-') {
            if (pos_count < 2) {
                pos_args[pos_count] = arg;
                pos_count += 1;
            }
            continue;
        }
        if (std.mem.eql(u8, arg, "--list") or std.mem.eql(u8, arg, "-l")) {
            list_mode = true;
        } else if (std.mem.eql(u8, arg, "--show-origin")) {
            show_origin = true;
        } else if (std.mem.eql(u8, arg, "--null") or std.mem.eql(u8, arg, "-z")) {
            nul_term = true;
        } else if (std.mem.eql(u8, arg, "--get")) {
            get_mode = true;
        } else if (std.mem.eql(u8, arg, "--get-all")) {
            get_all = true;
        } else if (std.mem.eql(u8, arg, "--get-regexp")) {
            get_regexp = true;
        } else if (std.mem.eql(u8, arg, "--type=bool")) {
            type_bool = true;
        } else if (std.mem.eql(u8, arg, "--add")) {
            add_mode = true;
        }
    }

    const config = repo.read("config") catch |err| switch (err) {
        error.FileNotFound => try repo.allocator.dupe(u8, ""),
        else => return err,
    };
    defer repo.allocator.free(config);

    if (list_mode) {
        const emitFile = struct {
            fn run(
                allocator: std.mem.Allocator,
                io: std.Io,
                file_path: []const u8,
                show_orig: bool,
                nul: bool,
                writer: *std.Io.Writer,
            ) !void {
                if (file_path.len == 0) return;
                const bytes = std.Io.Dir.cwd().readFileAlloc(io, file_path, allocator, .limited(256 * 1024)) catch |err| switch (err) {
                    error.FileNotFound, error.NotDir, error.AccessDenied => return,
                    else => return err,
                };
                defer allocator.free(bytes);
                const file_entries = try config_file.parseEntries(allocator, bytes);
                defer config_file.freeEntries(allocator, file_entries);
                for (file_entries) |entry| {
                    if (show_orig) {
                        try writer.print("file:{s}", .{file_path});
                        try writer.writeByte(if (nul) 0 else '\t');
                    }
                    if (nul) {
                        try writer.print("{s}\n{s}\x00", .{ entry.key, entry.value });
                    } else {
                        try writer.print("{s}={s}\n", .{ entry.key, entry.value });
                    }
                }
            }
        }.run;

        if (!invocation.config_nosystem_env) {
            const sys_path = invocation.config_system_env orelse "/etc/gitconfig";
            try emitFile(repo.allocator, repo.io, sys_path, show_origin, nul_term, out);
        }
        if (invocation.config_global_env) |glob_path| {
            try emitFile(repo.allocator, repo.io, glob_path, show_origin, nul_term, out);
        } else {
            if (invocation.xdg_config_home_env) |xdg| {
                var xdg_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
                if (std.mem.print(&xdg_buf, "{s}/git/config", .{xdg})) |p| {
                    try emitFile(repo.allocator, repo.io, p, show_origin, nul_term, out);
                } else |_| {}
            }
            if (invocation.home_env) |home| {
                var home_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
                if (std.mem.print(&home_buf, "{s}/.gitconfig", .{home})) |p| {
                    try emitFile(repo.allocator, repo.io, p, show_origin, nul_term, out);
                } else |_| {}
            }
        }

        var origin_buf: [std.Io.Dir.max_path_bytes + 16]u8 = undefined;
        var origin: []const u8 = "file:.git/config";
        if (show_origin) {
            var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            if (repo.common.realPath(repo.io, &path_buf)) |len| {
                origin = std.mem.print(&origin_buf, "file:{s}/config", .{path_buf[0..len]}) catch "file:.git/config";
            } else |_| {}
        }
        const entries = try config_file.parseEntries(repo.allocator, config);
        defer config_file.freeEntries(repo.allocator, entries);
        for (entries) |entry| {
            if (show_origin) {
                try out.writeAll(origin);
                try out.writeByte(if (nul_term) 0 else '\t');
            }
            if (nul_term) {
                try out.print("{s}\n{s}\x00", .{ entry.key, entry.value });
            } else {
                try out.print("{s}={s}\n", .{ entry.key, entry.value });
            }
        }
        for (invocation.config_overrides[0..invocation.config_override_count]) |ov| {
            var norm_buf: [cli.max_arg_bytes]u8 = undefined;
            const norm_key = normalizeConfigKey(&norm_buf, ov.key);
            if (show_origin) {
                try out.writeAll("command line:");
                try out.writeByte(if (nul_term) 0 else '\t');
            }
            if (nul_term) {
                try out.print("{s}\n{s}\x00", .{ norm_key, ov.value });
            } else {
                try out.print("{s}={s}\n", .{ norm_key, ov.value });
            }
        }
        return 0;
    }

    if (get_all or get_regexp) {
        const query = pos_args[0];
        const entries = try loadAllConfigEntries(repo, invocation, config);
        defer config_file.freeEntries(repo.allocator, entries);
        var found: usize = 0;
        for (entries) |entry| {
            const matched = if (get_regexp)
                matchesConfigRegexp(query, entry.key)
            else
                configKeyEqual(entry.key, query);
            if (!matched) continue;
            found += 1;
            if (get_regexp) {
                if (nul_term) {
                    try out.print("{s}\n{s}\x00", .{ entry.key, entry.value });
                } else {
                    try out.print("{s} {s}\n", .{ entry.key, entry.value });
                }
            } else {
                if (nul_term) {
                    try out.print("{s}\x00", .{entry.value});
                } else {
                    try out.print("{s}\n", .{entry.value});
                }
            }
        }
        return if (found == 0) 1 else 0;
    }

    if (get_mode or type_bool) {
        const key = pos_args[0];
        const entries = try loadAllConfigEntries(repo, invocation, config);
        defer config_file.freeEntries(repo.allocator, entries);
        var resolved: ?[]const u8 = null;
        for (entries) |entry| {
            if (configKeyEqual(entry.key, key)) resolved = entry.value;
        }
        const val = resolved orelse return 1;
        if (type_bool) {
            const bool_str: []const u8 = if (std.ascii.eqlIgnoreCase(val, "true") or std.mem.eql(u8, val, "1") or std.ascii.eqlIgnoreCase(val, "yes") or std.ascii.eqlIgnoreCase(val, "on"))
                "true"
            else if (std.ascii.eqlIgnoreCase(val, "false") or std.mem.eql(u8, val, "0") or std.ascii.eqlIgnoreCase(val, "no") or std.ascii.eqlIgnoreCase(val, "off"))
                "false"
            else
                return error.InvalidConfig;
            if (nul_term) {
                try out.print("{s}\x00", .{bool_str});
            } else {
                try out.print("{s}\n", .{bool_str});
            }
            return 0;
        }
        if (nul_term) {
            try out.print("{s}\x00", .{val});
        } else {
            try out.print("{s}\n", .{val});
        }
        return 0;
    }

    // Write form: config [--add] [--] <key> <value>
    const updated = try config_file.setOrAdd(repo.allocator, config, pos_args[0], pos_args[1], add_mode);
    defer repo.allocator.free(updated);
    try repo.write("config", updated);
    return 0;
}

const PendingLink = struct {
    oid: objects.Oid,
    kind: objects.Kind,
    promised: bool,
};

fn fsck(repo: Repo) !void {
    try repo.verifyPacks();
    try worktree.verifyIndexChecksum(repo);
    const head_ref = try repo.head();
    defer if (head_ref) |name| repo.allocator.free(name);
    const head_oid = repo.resolve("HEAD") catch |err| switch (err) {
        error.UnknownRef => if (head_ref != null) null else return err,
        else => return err,
    };
    const promisor = try repo.hasPromisorPacks();
    const oids = try repo.allOids();
    defer repo.allocator.free(oids);

    var kind_map: std.AutoHashMapUnmanaged(objects.Oid, objects.Kind) = .empty;
    defer kind_map.deinit(repo.allocator);
    const map_cap = std.math.cast(u32, oids.len) orelse return error.TooManyObjects;
    try kind_map.ensureTotalCapacity(repo.allocator, map_cap);

    var links: std.ArrayList(PendingLink) = .empty;
    defer links.deinit(repo.allocator);

    // Pass 1: verify every object once and record its kind + outgoing links.
    for (oids) |oid| {
        const object = try repo.objectVerified(oid);
        defer repo.allocator.free(object.data);
        kind_map.putAssumeCapacity(oid, object.kind);
        switch (object.kind) {
            .blob => {},
            .commit => {
                const commit = try graph.parseCommitOf(repo, oid, object.data);
                if (links.items.len >= max_fsck_links) return error.TooManyObjects;
                try links.append(repo.allocator, .{ .oid = commit.tree, .kind = .tree, .promised = false });
                for (commit.parents[0..commit.parent_count]) |parent| {
                    if (links.items.len >= max_fsck_links) return error.TooManyObjects;
                    try links.append(repo.allocator, .{ .oid = parent, .kind = .commit, .promised = false });
                }
            },
            .tree => try collectTreeLinks(repo.allocator, object.data, promisor, &links),
            .tag => {
                if (object.data.len < 48 or !std.mem.startsWith(u8, object.data, "object ") or object.data[47] != '\n') return error.InvalidTag;
                var lines = std.mem.splitScalar(u8, object.data[48..], '\n');
                const type_line = lines.next() orelse return error.InvalidTag;
                if (!std.mem.startsWith(u8, type_line, "type ")) return error.InvalidTag;
                const kind = std.meta.stringToEnum(objects.Kind, type_line[5..]) orelse return error.InvalidTag;
                if (links.items.len >= max_fsck_links) return error.TooManyObjects;
                try links.append(repo.allocator, .{
                    .oid = try objects.parseOid(object.data[7..47]),
                    .kind = kind,
                    .promised = promisor and kind == .blob,
                });
            },
        }
    }

    // Pass 2: validate HEAD, all object links, and all refs in O(1) via kind_map.
    if (head_oid) |oid| {
        const kind = kind_map.get(oid) orelse return error.UnknownObject;
        if (kind != .commit) return error.InvalidObject;
    }
    for (links.items) |link| {
        if (kind_map.get(link.oid)) |actual_kind| {
            if (actual_kind != link.kind) return error.InvalidObject;
        } else if (!link.promised) {
            return error.UnknownObject;
        }
    }
    const refs = try repo.refs();
    defer repo.freeRefs(refs);
    for (refs) |ref| {
        if (!kind_map.contains(ref.oid)) return error.UnknownObject;
    }
}

fn collectTreeLinks(allocator: std.mem.Allocator, data: []const u8, promisor: bool, links: *std.ArrayList(PendingLink)) !void {
    var names: std.StringHashMapUnmanaged(void) = .empty;
    defer names.deinit(allocator);
    var offset: usize = 0;
    while (offset < data.len) {
        const rest = data[offset..];
        const space = std.mem.findScalar(u8, rest, ' ') orelse return error.InvalidTree;
        const zero = std.mem.findScalar(u8, rest, 0) orelse return error.InvalidTree;
        if (zero <= space or rest.len - zero - 1 < 20) return error.InvalidTree;
        const name = rest[space + 1 .. zero];
        if (!worktree.validPath(name) or std.mem.findScalar(u8, name, '/') != null) return error.InvalidTree;
        if (names.count() >= worktree.max_entries) return error.TooManyFiles;
        if (names.contains(name)) return error.InvalidTree;
        try names.put(allocator, name, {});
        const mode = try std.fmt.parseInt(u32, rest[0..space], 8);
        const oid: objects.Oid = rest[zero + 1 ..][0..20].*;
        switch (mode) {
            0o40000 => {
                if (links.items.len >= max_fsck_links) return error.TooManyObjects;
                try links.append(allocator, .{ .oid = oid, .kind = .tree, .promised = false });
            },
            0o100644, 0o100755, 0o120000 => {
                if (links.items.len >= max_fsck_links) return error.TooManyObjects;
                try links.append(allocator, .{ .oid = oid, .kind = .blob, .promised = promisor });
            },
            0o160000 => {},
            else => return error.InvalidTree,
        }
        offset += zero + 21;
    }
}

fn setRemoteUrl(repo: Repo, name: []const u8, url: []const u8) !void {
    if (std.mem.findAny(u8, url, "\n\r\"\\#; \t") != null) return error.InvalidRemote;
    var expected_buf: [4096]u8 = undefined;
    const expected = std.mem.print(&expected_buf, "remote \"{s}\"", .{name}) catch return error.UnknownRemote;
    const bytes = try repo.read("config");
    defer repo.allocator.free(bytes);
    var output: std.Io.Writer.Allocating = .init(repo.allocator);
    defer output.deinit();
    var active = false;
    var replaced = false;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len > 0 and line[0] == '[') active = std.mem.endsWith(u8, line, "]") and std.mem.eql(u8, line[1 .. line.len - 1], expected);
        if (active) {
            if (std.mem.findScalar(u8, line, '=')) |equal| {
                if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..equal], " \t"), "url")) {
                    try output.writer.print("\turl = {s}\n", .{url});
                    replaced = true;
                    continue;
                }
            }
        }
        try output.writer.print("{s}\n", .{raw});
    }
    if (!replaced) return error.UnknownRemote;
    try repo.write("config", output.written());
}

fn branchStatusWithSep(repo: Repo, current: ?[]const u8, head_oid: objects.Oid, nul_terminated: bool, out: *std.Io.Writer) !void {
    const sep: u8 = if (nul_terminated) 0 else '\n';
    const name = current orelse {
        try out.print("## HEAD (no branch){c}", .{sep});
        return;
    };
    const branch = if (std.mem.startsWith(u8, name, "refs/heads/")) name[11..] else name;
    try out.print("## {s}", .{branch});
    const config = repo.read("config") catch |err| switch (err) {
        error.FileNotFound => {
            try out.writeByte(sep);
            return;
        },
        else => return err,
    };
    defer repo.allocator.free(config);
    var section_buf: [4096]u8 = undefined;
    const section = std.mem.print(&section_buf, "branch \"{s}\"", .{branch}) catch return error.InvalidConfig;
    if (config_file.value(config, section, "remote")) |remote| {
        if (config_file.value(config, section, "merge")) |merge_branch| {
            if (!std.mem.startsWith(u8, merge_branch, "refs/heads/")) return error.InvalidConfig;
            const short_merge = merge_branch[11..];
            var upstream_buf: [4096]u8 = undefined;
            const upstream = if (std.mem.eql(u8, remote, "."))
                short_merge
            else
                std.mem.print(&upstream_buf, "{s}/{s}", .{ remote, short_merge }) catch return error.InvalidConfig;
            try out.print("...{s}", .{upstream});
            var full_ref_buf: [4096]u8 = undefined;
            const full_ref = if (std.mem.eql(u8, remote, "."))
                merge_branch
            else
                std.mem.print(&full_ref_buf, "refs/remotes/{s}/{s}", .{ remote, short_merge }) catch return error.InvalidConfig;
            const upstream_oid = repo.resolveExactRef(full_ref) catch |err| switch (err) {
                error.UnknownRef, error.InvalidRef => {
                    try out.print(" [gone]{c}", .{sep});
                    return;
                },
                else => return err,
            };
            const counts = try graph.aheadBehind(repo, head_oid, upstream_oid);
            if (counts.ahead != 0 or counts.behind != 0) {
                try out.writeAll(" [");
                if (counts.ahead != 0) try out.print("ahead {d}", .{counts.ahead});
                if (counts.ahead != 0 and counts.behind != 0) try out.writeAll(", ");
                if (counts.behind != 0) try out.print("behind {d}", .{counts.behind});
                try out.writeByte(']');
            }
        }
    }
    try out.writeByte(sep);
}

fn branchStatusV2(
    repo: Repo,
    current: ?[]const u8,
    maybe_head_oid: ?objects.Oid,
    ahead_behind: bool,
    nul_terminated: bool,
    out: *std.Io.Writer,
) !void {
    const sep: u8 = if (nul_terminated) 0 else '\n';
    if (maybe_head_oid) |head_oid| {
        try out.print("# branch.oid {s}{c}", .{ objects.formatOid(head_oid), sep });
    } else {
        try out.print("# branch.oid (initial){c}", .{sep});
    }
    const name = current orelse {
        try out.print("# branch.head (detached){c}", .{sep});
        return;
    };
    const branch = if (std.mem.startsWith(u8, name, "refs/heads/")) name[11..] else name;
    try out.print("# branch.head {s}{c}", .{ branch, sep });
    const head_oid = maybe_head_oid orelse return;
    const config = repo.read("config") catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer repo.allocator.free(config);
    var section_buf: [4096]u8 = undefined;
    const section = std.mem.print(&section_buf, "branch \"{s}\"", .{branch}) catch return;
    const remote = config_file.value(config, section, "remote") orelse return;
    const merge_branch = config_file.value(config, section, "merge") orelse return;
    if (!std.mem.startsWith(u8, merge_branch, "refs/heads/")) return;
    const short_merge = merge_branch[11..];
    var upstream_buf: [4096]u8 = undefined;
    const upstream = if (std.mem.eql(u8, remote, "."))
        short_merge
    else
        std.mem.print(&upstream_buf, "{s}/{s}", .{ remote, short_merge }) catch return;
    try out.print("# branch.upstream {s}{c}", .{ upstream, sep });

    var full_ref_buf: [4096]u8 = undefined;
    const full_ref = if (std.mem.eql(u8, remote, "."))
        merge_branch
    else
        std.mem.print(&full_ref_buf, "refs/remotes/{s}/{s}", .{ remote, short_merge }) catch return;
    const upstream_oid = repo.resolveExactRef(full_ref) catch |err| switch (err) {
        error.UnknownRef, error.InvalidRef => return, // Omit # branch.ab when upstream is gone
        else => return err,
    };
    if (ahead_behind) {
        const counts = try graph.aheadBehind(repo, head_oid, upstream_oid);
        try out.print("# branch.ab +{d} -{d}{c}", .{ counts.ahead, counts.behind, sep });
    } else {
        try out.print("# branch.ab +? -?{c}", .{sep});
    }
}

const status_hex_digits = "0123456789abcdef";

fn writeMode6(dst: *[6]u8, mode: u32) void {
    switch (mode) {
        0o100644 => dst.* = "100644".*,
        0o100755 => dst.* = "100755".*,
        0o120000 => dst.* = "120000".*,
        0o000000 => dst.* = "000000".*,
        0o160000 => dst.* = "160000".*,
        0o040000 => dst.* = "040000".*,
        else => {
            var v = mode;
            var i: usize = 6;
            while (i > 0) {
                i -= 1;
                dst[i] = '0' + @as(u8, @truncate(v & 7));
                v >>= 3;
            }
        },
    }
}

fn writeOidHex(dst: *[40]u8, oid: objects.Oid) void {
    const v: @Vector(16, u8) = oid[0..16].*;
    const hi: @Vector(16, u8) = v >> @as(@Vector(16, u3), @splat(4));
    const lo: @Vector(16, u8) = v & @as(@Vector(16, u8), @splat(0x0f));
    const nine: @Vector(16, u8) = @splat(9);
    const zero_ch: @Vector(16, u8) = @splat('0');
    const alpha_adj: @Vector(16, u8) = @splat('a' - '0' - 10);
    const z: @Vector(16, u8) = @splat(0);
    const hi_hex = hi + zero_ch + @select(u8, hi > nine, alpha_adj, z);
    const lo_hex = lo + zero_ch + @select(u8, lo > nine, alpha_adj, z);
    const out_lo = @shuffle(u8, hi_hex, lo_hex, [16]i32{ 0, -1, 1, -2, 2, -3, 3, -4, 4, -5, 5, -6, 6, -7, 7, -8 });
    const out_hi = @shuffle(u8, hi_hex, lo_hex, [16]i32{ 8, -9, 9, -10, 10, -11, 11, -12, 12, -13, 13, -14, 14, -15, 15, -16 });
    dst[0..16].* = out_lo;
    dst[16..32].* = out_hi;
    inline for (16..20) |i| {
        const b = oid[i];
        dst[i * 2] = status_hex_digits[b >> 4];
        dst[i * 2 + 1] = status_hex_digits[b & 0x0f];
    }
}

fn emitStatusEntry(
    out: *worktree.FastOut,
    porcelain_v2: bool,
    nul_terminated: bool,
    quote_path: bool,
    x_raw: u8,
    y_raw: u8,
    m_head: u32,
    m_index: u32,
    m_worktree: u32,
    oid_head: objects.Oid,
    oid_index: objects.Oid,
    path: []const u8,
) !void {
    const prefix_len: usize = if (porcelain_v2) 113 else 3;
    const unquoted = nul_terminated or !worktree.pathNeedsQuote(path, quote_path, true);
    const total_needed: usize = if (unquoted) prefix_len + path.len + 1 else prefix_len;
    if (try out.ensureSpace(total_needed)) {
        const dst = out.buf[out.len..];
        if (porcelain_v2) {
            dst[0] = '1';
            dst[1] = ' ';
            dst[2] = if (x_raw == ' ') '.' else x_raw;
            dst[3] = if (y_raw == ' ') '.' else y_raw;
            dst[4..10].* = " N... ".*;
            writeMode6(dst[10..16], m_head);
            dst[16] = ' ';
            writeMode6(dst[17..23], m_index);
            dst[23] = ' ';
            writeMode6(dst[24..30], m_worktree);
            dst[30] = ' ';
            writeOidHex(dst[31..71], oid_head);
            dst[71] = ' ';
            if (oidEql(oid_head, oid_index)) {
                objects.copyBytes(dst[72..112], dst[31..71]);
            } else {
                writeOidHex(dst[72..112], oid_index);
            }
            dst[112] = ' ';
        } else {
            dst[0] = x_raw;
            dst[1] = y_raw;
            dst[2] = ' ';
        }
        if (unquoted) {
            objects.copyBytes(dst[prefix_len..][0..path.len], path);
            dst[prefix_len + path.len] = if (nul_terminated) 0 else '\n';
            out.len += total_needed;
            return;
        }
        out.len += prefix_len;
        try out.flush();
        try writePath(out.writer, path, quote_path);
        try out.writer.writeByte('\n');
        return;
    }

    // Fallback for extraordinarily long paths (> 32 KiB).
    var prefix_buf: [113]u8 = @splat(0);
    if (porcelain_v2) {
        prefix_buf[0] = '1';
        prefix_buf[1] = ' ';
        prefix_buf[2] = if (x_raw == ' ') '.' else x_raw;
        prefix_buf[3] = if (y_raw == ' ') '.' else y_raw;
        prefix_buf[4..10].* = " N... ".*;
        writeMode6(prefix_buf[10..16], m_head);
        prefix_buf[16] = ' ';
        writeMode6(prefix_buf[17..23], m_index);
        prefix_buf[23] = ' ';
        writeMode6(prefix_buf[24..30], m_worktree);
        prefix_buf[30] = ' ';
        writeOidHex(prefix_buf[31..71], oid_head);
        prefix_buf[71] = ' ';
        if (oidEql(oid_head, oid_index)) {
            objects.copyBytes(prefix_buf[72..112], prefix_buf[31..71]);
        } else {
            writeOidHex(prefix_buf[72..112], oid_index);
        }
        prefix_buf[112] = ' ';
    } else {
        prefix_buf[0] = x_raw;
        prefix_buf[1] = y_raw;
        prefix_buf[2] = ' ';
    }
    try out.flush();
    try out.writer.writeAll(prefix_buf[0..prefix_len]);
    if (nul_terminated) {
        try out.writer.writeAll(path);
        try out.writer.writeByte(0);
    } else {
        try writePath(out.writer, path, quote_path);
        try out.writer.writeByte('\n');
    }
}

fn expandUntrackedDirs(
    allocator: std.mem.Allocator,
    io: std.Io,
    root_dir: std.Io.Dir,
    matcher: *ignore.Matcher,
    pathspecs: *const diff.Pathspecs,
    untracked: *std.ArrayList([]u8),
) !void {
    var expanded: std.ArrayList([]u8) = .empty;
    errdefer {
        for (expanded.items) |p| allocator.free(p);
        expanded.deinit(allocator);
    }
    var visited: usize = 0;
    for (untracked.items) |item| {
        if (item.len == 0 or item[item.len - 1] != '/') {
            const copy = try allocator.dupe(u8, item);
            errdefer allocator.free(copy);
            try expanded.append(allocator, copy);
            continue;
        }
        const dir_rel = item[0 .. item.len - 1];
        const sub_dir = root_dir.openDir(io, dir_rel, .{ .iterate = true, .follow_symlinks = false }) catch continue;
        defer sub_dir.close(io);
        var walker = try sub_dir.walk(allocator);
        defer Repo.finishWalk(&walker, io);
        var path_buf: [4096]u8 = @splat(0);
        while (try walker.next(io)) |entry| {
            visited += 1;
            if (visited > worktree.max_entries) return error.TooManyFiles;
            if (std.ascii.eqlIgnoreCase(entry.basename, ".git")) {
                if (entry.kind == .directory) walker.leave(io);
                continue;
            }
            const full = std.mem.print(&path_buf, "{s}/{s}", .{ dir_rel, entry.path }) catch continue;
            if (try isIgnoredWithAncestors(matcher, full, entry.kind == .directory)) {
                if (entry.kind == .directory) walker.leave(io);
                continue;
            }
            if (entry.kind == .directory) continue;
            if (pathspecs.len > 0 and !try pathspecs.matches(full)) continue;
            if (expanded.items.len >= worktree.max_entries) return error.TooManyFiles;
            const owned = try allocator.dupe(u8, full);
            errdefer allocator.free(owned);
            try expanded.append(allocator, owned);
        }
    }
    for (untracked.items) |p| allocator.free(p);
    untracked.deinit(allocator);
    untracked.* = expanded;
}

fn hasUntrackedFile(
    io: std.Io,
    allocator: std.mem.Allocator,
    parent_dir: std.Io.Dir,
    name: []const u8,
    matcher: *ignore.Matcher,
    pathspecs: *const diff.Pathspecs,
    path: []const u8,
) !bool {
    const dir = parent_dir.openDir(io, name, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.SymLinkLoop => return false,
        else => return err,
    };
    defer dir.close(io);
    var walker = try dir.walk(allocator);
    defer Repo.finishWalk(&walker, io);
    var full_buf: [4096]u8 = undefined;
    var count: usize = 0;
    while (try walker.next(io)) |entry| {
        count += 1;
        if (count > worktree.max_entries) return error.TooManyFiles;
        const full = std.mem.print(&full_buf, "{s}/{s}", .{ path, entry.path }) catch return error.UnsafeTreePath;
        if (try matcher.isIgnored(full, entry.kind == .directory)) {
            if (entry.kind == .directory) walker.leave(io);
            continue;
        }
        if (entry.kind != .directory) {
            if (pathspecs.len == 0 or try pathspecs.matches(full)) return true;
        }
    }
    return false;
}

fn freeWorktreeHeads(allocator: std.mem.Allocator, heads: *std.StringHashMapUnmanaged(void)) void {
    var it = heads.keyIterator();
    while (it.next()) |key| allocator.free(key.*);
    heads.deinit(allocator);
}

fn addHeadRef(allocator: std.mem.Allocator, heads: *std.StringHashMapUnmanaged(void), data: []const u8) !void {
    if (!std.mem.startsWith(u8, data, "ref: ")) return;
    const target = std.mem.trimEnd(u8, data[5..], "\r\n");
    if (heads.contains(target)) return;
    try heads.ensureUnusedCapacity(allocator, 1);
    const owned = try allocator.dupe(u8, target);
    heads.putAssumeCapacity(owned, {});
}

fn collectWorktreeHeads(repo: Repo) !std.StringHashMapUnmanaged(void) {
    var heads: std.StringHashMapUnmanaged(void) = .empty;
    errdefer freeWorktreeHeads(repo.allocator, &heads);
    const original_head = try repo.common.readFileAlloc(repo.io, "HEAD", repo.allocator, .limited(4096));
    defer repo.allocator.free(original_head);
    try addHeadRef(repo.allocator, &heads, original_head);
    const dir = repo.common.openDir(repo.io, "worktrees", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return heads,
        else => return err,
    };
    defer dir.close(repo.io);
    var iterator = dir.iterate();
    var path_buf: [4096]u8 = undefined;
    var count: usize = 0;
    while (try iterator.next(repo.io)) |entry| {
        count += 1;
        if (count > 1024) return error.TooManyWorktrees;
        if (entry.kind != .directory) continue;
        const path = std.mem.print(&path_buf, "{s}/HEAD", .{entry.name}) catch return error.InvalidPath;
        const head = try dir.readFileAlloc(repo.io, path, repo.allocator, .limited(4096));
        defer repo.allocator.free(head);
        try addHeadRef(repo.allocator, &heads, head);
    }
    return heads;
}

fn checkedOutElsewhere(repo: Repo, ref: []const u8) !bool {
    const original_head = try repo.common.readFileAlloc(repo.io, "HEAD", repo.allocator, .limited(4096));
    defer repo.allocator.free(original_head);
    if (std.mem.startsWith(u8, original_head, "ref: ") and std.mem.eql(u8, std.mem.trimEnd(u8, original_head[5..], "\r\n"), ref)) return true;
    const dir = repo.common.openDir(repo.io, "worktrees", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer dir.close(repo.io);
    var iterator = dir.iterate();
    var path_buf: [4096]u8 = undefined;
    var count: usize = 0;
    while (try iterator.next(repo.io)) |entry| {
        count += 1;
        if (count > 1024) return error.TooManyWorktrees;
        if (entry.kind != .directory) continue;
        const path = std.mem.print(&path_buf, "{s}/HEAD", .{entry.name}) catch return error.InvalidPath;
        const head = try dir.readFileAlloc(repo.io, path, repo.allocator, .limited(4096));
        defer repo.allocator.free(head);
        if (std.mem.startsWith(u8, head, "ref: ") and std.mem.eql(u8, std.mem.trimEnd(u8, head[5..], "\r\n"), ref)) return true;
    }
    return false;
}

fn detachedLabel(repo: Repo) !struct { name: []u8, at: bool } {
    const head = try repo.resolve("HEAD");
    const hex = objects.formatOid(head);
    const logs = repo.read("logs/HEAD") catch |err| switch (err) {
        error.FileNotFound => return .{ .name = try repo.allocator.dupe(u8, hex[0..7]), .at = true },
        else => return err,
    };
    defer repo.allocator.free(logs);
    var candidate: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, logs, '\n');
    while (lines.next()) |line| {
        const message = std.mem.find(u8, line, "\tcheckout: moving from ") orelse continue;
        const text = line[message + 1 ..];
        const to = std.mem.find(u8, text, " to ") orelse continue;
        candidate = text[to + 4 ..];
    }
    if (candidate) |name| {
        if (name.len > 0) {
            const resolved = repo.resolve(name) catch |err| switch (err) {
                error.UnknownRef => null,
                else => return err,
            };
            const at = if (resolved) |oid| std.mem.eql(u8, &oid, &head) else false;
            var is_hex = name.len == 40;
            for (name) |byte| if (!std.ascii.isHex(byte)) {
                is_hex = false;
                break;
            };
            return .{ .name = try repo.allocator.dupe(u8, if (is_hex) name[0..7] else name), .at = at };
        }
    }
    return .{ .name = try repo.allocator.dupe(u8, hex[0..7]), .at = true };
}

fn writePath(out: *std.Io.Writer, path: []const u8, quote_path: bool) !void {
    return writePathOpts(out, path, quote_path, true);
}

fn writePathOpts(out: *std.Io.Writer, path: []const u8, quote_path: bool, quote_space: bool) !void {
    if (!worktree.pathNeedsQuote(path, quote_path, quote_space)) return out.writeAll(path);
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

fn latestTaggedCommit(repo: Repo, out: *std.Io.Writer) !void {
    const refs = try repo.refsWithSymrefsFiltered(&.{"refs/tags"});
    defer repo.freeRefDetails(refs);
    var selected: ?objects.Oid = null;
    var selected_name: []const u8 = "";
    var timestamp: i64 = std.math.minInt(i64);
    var header: graph.CommitHeader = undefined;
    var fc: @import("commit_graph.zig").FastCommit = undefined;
    for (refs) |ref| {
        if (!std.mem.startsWith(u8, ref.name, "refs/tags/")) continue;
        var commit_oid: objects.Oid = @splat(0);
        var commit_time: i64 = 0;
        var resolved = false;
        if (repo.cg) |cg| {
            const candidate = ref.peeled_oid orelse ref.oid;
            if (try cg.lookupIndex(repo.allocator, repo.io, repo.common, candidate)) |cg_idx| {
                if (try cg.loadFastInto(repo.io, cg_idx, &fc)) {
                    commit_oid = candidate;
                    commit_time = fc.committer_time;
                    resolved = true;
                }
            }
        }
        if (!resolved) {
            const peeled = graph.peelObject(repo, ref.oid) catch continue;
            defer repo.allocator.free(peeled.object.data);
            if (peeled.object.kind != .commit) continue;
            try graph.parseCommitHeader(peeled.object.data, &header);
            commit_oid = peeled.oid;
            commit_time = header.committer_time;
        }
        const better = selected == null or
            commit_time > timestamp or
            (commit_time == timestamp and std.mem.order(u8, ref.name, selected_name) == .lt);
        if (better) {
            selected = commit_oid;
            selected_name = ref.name;
            timestamp = commit_time;
        }
    }
    if (selected) |oid| try out.print("{s}\n", .{objects.formatOid(oid)});
}

fn showRefCommand(repo: Repo, opts: cli.ShowRefOptions, output: *std.Io.Writer) !u8 {
    if (opts.exists) {
        var cursor: usize = 0;
        const name = opts.nextName(&cursor) orelse return error.InvalidArguments;
        const exists = repo.exactRefExists(name) catch |err| {
            std.debug.print("error: failed to look up reference: {s}\n", .{@errorName(err)});
            return 1;
        };
        if (!exists) std.debug.print("error: reference does not exist\n", .{});
        return if (exists) 0 else 2;
    }
    if (opts.exclude_existing) |prefix| {
        try showRefExcludeExisting(repo, output, prefix);
        return 0;
    }
    if (opts.verify) {
        var cursor: usize = 0;
        while (opts.nextName(&cursor)) |name| {
            const oid = repo.resolveExactRef(name) catch |err| switch (err) {
                error.UnknownRef, error.InvalidRef, error.InvalidOid, error.NotDir, error.IsDir => {
                    if (opts.quiet) return 1;
                    std.debug.print("fatal: '{s}' - not a valid ref\n", .{name});
                    return 128;
                },
                else => return err,
            };
            try writeShowRef(repo, opts, output, name, oid);
        }
        return 0;
    }
    const refs = try repo.refs();
    defer repo.freeRefs(refs);
    sortRefsByName(refs);
    const symrefs = try collectSymRefs(repo);
    defer freeSymRefs(repo.allocator, symrefs);
    var matched = opts.head and try showRefHead(repo, opts, output);
    var ri: usize = 0;
    var si: usize = 0;
    while (ri < refs.len or si < symrefs.len) {
        while (si < symrefs.len and symrefs[si].oid == null) si += 1;
        if (ri >= refs.len and si >= symrefs.len) break;
        const take_sym = if (ri >= refs.len)
            true
        else if (si >= symrefs.len)
            false
        else
            std.mem.order(u8, symrefs[si].name, refs[ri].name) == .lt;
        const name = if (take_sym) symrefs[si].name else refs[ri].name;
        const oid = if (take_sym) (symrefs[si].oid orelse {
            si += 1;
            continue;
        }) else refs[ri].oid;
        if (take_sym) si += 1 else ri += 1;
        if (opts.branches or opts.tags) {
            const keep = (opts.branches and std.mem.startsWith(u8, name, "refs/heads/")) or
                (opts.tags and std.mem.startsWith(u8, name, "refs/tags/"));
            if (!keep) continue;
        }
        if (!showRefMatches(name, opts)) continue;
        try writeShowRef(repo, opts, output, name, oid);
        matched = true;
    }
    return if (matched) 0 else 1;
}

fn showRefHead(repo: Repo, opts: cli.ShowRefOptions, output: *std.Io.Writer) !bool {
    const oid = repo.resolveExactRef("HEAD") catch |err| switch (err) {
        error.UnknownRef => return false,
        else => return err,
    };
    try writeShowRef(repo, opts, output, "HEAD", oid);
    return true;
}

fn showRefMatches(name: []const u8, opts: cli.ShowRefOptions) bool {
    if (opts.name_count == 0) return true;
    var cursor: usize = 0;
    while (opts.nextName(&cursor)) |pattern| {
        if (pattern.len == 0 or !std.mem.endsWith(u8, name, pattern)) continue;
        const start = name.len - pattern.len;
        if (start == 0 or name[start - 1] == '/') return true;
    }
    return false;
}

fn showRefOidLength(repo: Repo, hex: *const [40]u8, oid: objects.Oid, min_len: usize) !usize {
    for (min_len..hex.len) |len| {
        const found = repo.resolve(hex[0..len]) catch |err| switch (err) {
            error.AmbiguousObject, error.UnknownRef => continue,
            else => return err,
        };
        if (std.mem.eql(u8, &found, &oid)) return len;
    }
    return hex.len;
}

fn writeShowRef(repo: Repo, opts: cli.ShowRefOptions, output: *std.Io.Writer, name: []const u8, oid: objects.Oid) !void {
    const hex = objects.formatOid(oid);
    if (!try repo.hasObject(oid)) {
        std.debug.print("fatal: git show-ref: bad ref {s} ({s})\n", .{ name, &hex });
        return error.BadShowRefObject;
    }
    if (opts.quiet) return;
    const len = try showRefOidLength(repo, &hex, oid, opts.abbrev);
    if (opts.hash_only) {
        try output.print("{s}\n", .{hex[0..len]});
    } else {
        try output.print("{s} {s}\n", .{ hex[0..len], name });
    }
    if (opts.dereference) {
        const peeled = try graph.peel(repo, oid);
        if (!std.mem.eql(u8, &peeled, &oid)) {
            const peeled_hex = objects.formatOid(peeled);
            const peeled_len = try showRefOidLength(repo, &peeled_hex, peeled, opts.abbrev);
            try output.print("{s} {s}^{{}}\n", .{ peeled_hex[0..peeled_len], name });
        }
    }
}

fn showRefExcludeExisting(repo: Repo, output: *std.Io.Writer, prefix: []const u8) !void {
    const max_input_bytes = 16 * 1024 * 1024;
    const input = try readBoundedFile(repo.allocator, repo.io, std.Io.File.stdin(), max_input_bytes);
    defer repo.allocator.free(input);
    var lines = std.mem.tokenizeScalar(u8, input, '\n');
    while (lines.next()) |raw_line| {
        const line = if (std.mem.endsWith(u8, raw_line, "^{}")) raw_line[0 .. raw_line.len - 3] else raw_line;
        const start = if (std.mem.findLastAny(u8, line, " \t")) |index| index + 1 else 0;
        const name = line[start..];
        if (!std.mem.startsWith(u8, name, prefix)) continue;
        if (!Repo.validRef(name)) {
            std.debug.print("warning: ref '{s}' ignored\n", .{name});
            continue;
        }
        if (!try repo.exactRefExists(name)) try output.print("{s}\n", .{line});
    }
}

fn sortRefsByName(refs: []Repo.Ref) void {
    if (refs.len < 2) return;
    var already_sorted = true;
    for (0..refs.len - 1) |i| {
        if (orderFast(refs[i].name, refs[i + 1].name) == .gt) {
            already_sorted = false;
            break;
        }
    }
    if (already_sorted) return;
    std.mem.sort(Repo.Ref, refs, {}, struct {
        fn less(_: void, a: Repo.Ref, b: Repo.Ref) bool {
            return orderFast(a.name, b.name) == .lt;
        }
    }.less);
}

fn writeGitDir(repo: Repo, out: *std.Io.Writer) !void {
    if (repo.is_bare) {
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try repo.git.realPath(repo.io, &path_buf);
        try out.print("{s}\n", .{path_buf[0..len]});
        return;
    }
    const pointer = repo.dir.readFileAlloc(repo.io, ".git", repo.allocator, .limited(4096)) catch |err| switch (err) {
        error.IsDir => {
            try out.writeAll(".git\n");
            return;
        },
        error.FileNotFound => {
            var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const len = try repo.git.realPath(repo.io, &path_buf);
            try out.print("{s}\n", .{path_buf[0..len]});
            return;
        },
        else => return err,
    };
    defer repo.allocator.free(pointer);
    if (!std.mem.startsWith(u8, pointer, "gitdir: ")) return error.InvalidGitDirectory;
    const target = std.mem.trimEnd(u8, pointer[8..], "\r\n");
    // misra-lint: allow deprecated_api std.fs.path.isAbsolute is current; this is not deprecated std.Io.Dir.path.
    if (std.fs.path.isAbsolute(target)) {
        try out.print("{s}\n", .{target});
    } else {
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try repo.git.realPath(repo.io, &path_buf);
        try out.print("{s}\n", .{path_buf[0..len]});
    }
}

fn writePrettyTree(data: []const u8, out: *std.Io.Writer) !void {
    var offset: usize = 0;
    while (offset < data.len) {
        const rest = data[offset..];
        const space = std.mem.findScalar(u8, rest, ' ') orelse return error.InvalidTree;
        const zero = std.mem.findScalar(u8, rest, 0) orelse return error.InvalidTree;
        if (zero <= space or rest.len - zero - 1 < 20) return error.InvalidTree;
        const mode = try std.fmt.parseInt(u32, rest[0..space], 8);
        const name = rest[space + 1 .. zero];
        const oid: objects.Oid = rest[zero + 1 ..][0..20].*;
        const kind_str: []const u8 = switch (mode) {
            0o40000 => "tree",
            0o100644, 0o100755, 0o120000 => "blob",
            0o160000 => "commit",
            else => return error.InvalidTree,
        };
        const hex = objects.formatOid(oid);
        try out.print("{o:0>6} {s} {s}\t{s}\n", .{ mode, kind_str, &hex, name });
        offset += zero + 21;
    }
}

const SymRef = struct {
    name: []u8,
    target: []u8,
    oid: ?objects.Oid,
};

fn freeSymRefs(allocator: std.mem.Allocator, list: []SymRef) void {
    for (list) |item| {
        allocator.free(item.name);
        allocator.free(item.target);
    }
    allocator.free(list);
}

fn collectSymRefs(repo: Repo) ![]SymRef {
    var list: std.ArrayList(SymRef) = .empty;
    errdefer {
        for (list.items) |item| {
            repo.allocator.free(item.name);
            repo.allocator.free(item.target);
        }
        list.deinit(repo.allocator);
    }
    const refs_dir = repo.common.openDir(repo.io, "refs", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return list.toOwnedSlice(repo.allocator),
        else => return err,
    };
    defer refs_dir.close(repo.io);
    var walker = try refs_dir.walk(repo.allocator);
    defer Repo.finishWalk(&walker, repo.io);
    var visits: usize = 0;
    var path_buf: [4096]u8 = undefined;
    while (try walker.next(repo.io)) |entry| {
        visits += 1;
        if (visits > Repo.max_refs) return error.TooManyRefs;
        if (entry.kind != .file) continue;
        const path = try std.mem.print(&path_buf, "refs/{s}", .{entry.path});
        const bytes = try repo.read(path);
        defer repo.allocator.free(bytes);
        if (!std.mem.startsWith(u8, bytes, "ref: ")) continue;
        const target = std.mem.trim(u8, bytes[5..], "\r\n");
        const oid = repo.resolve(target) catch |err| switch (err) {
            error.UnknownRef => null,
            else => return err,
        };
        if (list.items.len >= Repo.max_refs) return error.TooManyRefs;
        try list.ensureUnusedCapacity(repo.allocator, 1);
        const owned_name = try repo.allocator.dupe(u8, path);
        errdefer repo.allocator.free(owned_name);
        const owned_target = try repo.allocator.dupe(u8, target);
        list.appendAssumeCapacity(.{ .name = owned_name, .target = owned_target, .oid = oid });
    }
    std.mem.sort(SymRef, list.items, {}, struct {
        fn less(_: void, a: SymRef, b: SymRef) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.less);
    return list.toOwnedSlice(repo.allocator);
}

fn writeGitCommonDir(repo: Repo, out: *std.Io.Writer) !void {
    if (repo.is_bare) {
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try repo.common.realPath(repo.io, &path_buf);
        try out.print("{s}\n", .{path_buf[0..len]});
        return;
    }
    const pointer = repo.dir.readFileAlloc(repo.io, ".git", repo.allocator, .limited(4096)) catch |err| switch (err) {
        error.IsDir => {
            try out.writeAll(".git\n");
            return;
        },
        error.FileNotFound => {
            var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const len = try repo.common.realPath(repo.io, &path_buf);
            try out.print("{s}\n", .{path_buf[0..len]});
            return;
        },
        else => return err,
    };
    repo.allocator.free(pointer);
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try repo.common.realPath(repo.io, &path_buf);
    try out.print("{s}\n", .{path_buf[0..len]});
}

fn resolveIndexEntryOid(repo: Repo, stage_spec: []const u8) !?objects.Oid {
    // Handles ":0:<path>" or ":<path>" (stage 0).
    if (!std.mem.startsWith(u8, stage_spec, ":")) return null;
    const rest = stage_spec[1..];
    var want_stage: u2 = 0;
    var path = rest;
    if (rest.len >= 2 and rest[1] == ':' and rest[0] >= '0' and rest[0] <= '3') {
        want_stage = @intCast(rest[0] - '0');
        path = rest[2..];
    }
    const idx = worktree.indexBorrowed(repo) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer idx.deinit(repo.allocator);
    for (idx.entries) |entry| {
        if (entry.stage == want_stage and std.mem.eql(u8, entry.path, path)) {
            return entry.oid;
        }
    }
    return null;
}

fn writeGitPath(repo: Repo, sub_path: []const u8, absolute: bool, output: *std.Io.Writer) !void {
    if (std.mem.eql(u8, sub_path, "index")) {
        if (repo.index_file) |custom| {
            try output.print("{s}\n", .{custom});
            return;
        }
    }
    if (repo.objects_dir) |od| {
        if (std.mem.eql(u8, sub_path, "objects")) {
            var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const len = try od.realPath(repo.io, &path_buf);
            try output.print("{s}\n", .{path_buf[0..len]});
            return;
        }
        if (std.mem.startsWith(u8, sub_path, "objects/")) {
            var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const len = try od.realPath(repo.io, &path_buf);
            try output.print("{s}/{s}\n", .{ path_buf[0..len], sub_path["objects/".len..] });
            return;
        }
    }
    const is_common = std.mem.eql(u8, sub_path, "objects") or
        std.mem.startsWith(u8, sub_path, "objects/") or
        std.mem.eql(u8, sub_path, "refs") or
        std.mem.startsWith(u8, sub_path, "refs/");
    if (absolute or repo.is_bare) {
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const base = if (is_common) repo.common else repo.git;
        const len = try base.realPath(repo.io, &path_buf);
        try output.print("{s}/{s}\n", .{ path_buf[0..len], sub_path });
        return;
    }
    // Check if `.git` is a directory (standard repo) or file (worktree)
    const pointer = repo.dir.readFileAlloc(repo.io, ".git", repo.allocator, .limited(4096)) catch |err| switch (err) {
        error.IsDir => {
            try output.print(".git/{s}\n", .{sub_path});
            return;
        },
        error.FileNotFound => {
            var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const base = if (is_common) repo.common else repo.git;
            const len = try base.realPath(repo.io, &path_buf);
            try output.print("{s}/{s}\n", .{ path_buf[0..len], sub_path });
            return;
        },
        else => return err,
    };
    repo.allocator.free(pointer);
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = if (is_common) repo.common else repo.git;
    const len = try base.realPath(repo.io, &path_buf);
    try output.print("{s}/{s}\n", .{ path_buf[0..len], sub_path });
}

fn revParseCommand(repo: Repo, args: []const []const u8, output: *std.Io.Writer) !u8 {
    // Handle multi-flag or single-flag metadata queries.
    {
        var all_meta = true;
        var path_abs = false;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (std.mem.eql(u8, arg, "--show-toplevel") or
                std.mem.eql(u8, arg, "--git-dir") or
                std.mem.eql(u8, arg, "--absolute-git-dir") or
                std.mem.eql(u8, arg, "--git-common-dir") or
                std.mem.eql(u8, arg, "--is-inside-work-tree") or
                std.mem.eql(u8, arg, "--path-format=absolute"))
            {
                continue;
            }
            if (std.mem.eql(u8, arg, "--git-path")) {
                i += 1;
                continue;
            }
            all_meta = false;
            break;
        }
        if (all_meta) {
            var j: usize = 0;
            while (j < args.len) : (j += 1) {
                const arg = args[j];
                if (std.mem.eql(u8, arg, "--path-format=absolute")) {
                    path_abs = true;
                } else if (std.mem.eql(u8, arg, "--is-inside-work-tree")) {
                    try output.writeAll(if (repo.is_bare) "false\n" else "true\n");
                } else if (std.mem.eql(u8, arg, "--show-toplevel")) {
                    if (repo.is_bare) return error.NotInWorkTree;
                    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
                    const len = try repo.dir.realPath(repo.io, &path_buf);
                    try output.print("{s}\n", .{path_buf[0..len]});
                } else if (std.mem.eql(u8, arg, "--git-dir")) {
                    try writeGitDir(repo, output);
                } else if (std.mem.eql(u8, arg, "--absolute-git-dir")) {
                    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
                    const len = try repo.git.realPath(repo.io, &path_buf);
                    try output.print("{s}\n", .{path_buf[0..len]});
                } else if (std.mem.eql(u8, arg, "--git-common-dir")) {
                    try writeGitCommonDir(repo, output);
                } else if (std.mem.eql(u8, arg, "--git-path")) {
                    j += 1;
                    try writeGitPath(repo, args[j], path_abs, output);
                }
            }
            return 0;
        }
    }

    if (args.len == 1) {
        try output.print("{s}\n", .{objects.formatOid(try graph.resolveRev(repo, args[0]))});
        return 0;
    }

    if (args.len == 2 and std.mem.eql(u8, args[0], "--abbrev-ref")) {
        const head = try repo.head();
        defer if (head) |value| repo.allocator.free(value);
        if (head) |value| {
            const name = if (std.mem.startsWith(u8, value, "refs/heads/")) value[11..] else value;
            try output.print("{s}\n", .{name});
        } else {
            try output.writeAll("HEAD\n");
        }
        return 0;
    }

    if (args.len == 2 and std.mem.eql(u8, args[0], "--symbolic-full-name")) {
        const name = args[1];
        if (std.mem.eql(u8, name, "HEAD")) {
            const head = try repo.head();
            defer if (head) |value| repo.allocator.free(value);
            if (head) |value| try output.print("{s}\n", .{value});
            return 0;
        }
        const prefixes = [_][]const u8{ "", "refs/", "refs/tags/", "refs/heads/", "refs/remotes/" };
        var cand_buf: [4096]u8 = undefined;
        for (prefixes) |prefix| {
            const full = std.mem.print(&cand_buf, "{s}{s}", .{ prefix, name }) catch continue;
            if (repo.resolveExactRef(full)) |_| {
                try output.print("{s}\n", .{full});
                return 0;
            } else |_| {}
        }
        return error.UnknownRef;
    }

    if (args.len == 2 and (std.mem.eql(u8, args[0], "--short") or std.mem.startsWith(u8, args[0], "--short="))) {
        const short_len: usize = if (std.mem.startsWith(u8, args[0], "--short=")) blk: {
            const parsed = try std.fmt.parseInt(usize, args[0]["--short=".len..], 10);
            break :blk @min(@max(parsed, 4), 40);
        } else 7;
        const hex = objects.formatOid(try graph.resolveRev(repo, args[1]));
        try output.print("{s}\n", .{hex[0..short_len]});
        return 0;
    }

    var quiet = false;
    var rev: []const u8 = "";
    var after_end_of_options = false;
    for (args) |arg| {
        if (after_end_of_options) {
            rev = arg;
            break;
        }
        if (std.mem.eql(u8, arg, "--end-of-options")) {
            after_end_of_options = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--quiet") or std.mem.eql(u8, arg, "-q")) {
            quiet = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--verify")) continue;
        rev = arg;
    }
    if (std.mem.startsWith(u8, rev, ":")) {
        const maybe_oid = try resolveIndexEntryOid(repo, rev);
        if (maybe_oid) |oid| {
            try output.print("{s}\n", .{objects.formatOid(oid)});
            return 0;
        }
        return if (quiet) 1 else error.UnknownRef;
    }
    const oid = graph.resolveRev(repo, rev) catch |err| switch (err) {
        error.UnknownRef, error.InvalidRef, error.InvalidObject, error.NotCommit, error.UnknownObject => {
            if (quiet) return 1;
            return err;
        },
        else => return err,
    };
    try output.print("{s}\n", .{objects.formatOid(oid)});
    return 0;
}

fn listRemotesVerbose(allocator: std.mem.Allocator, config: []const u8, output: *std.Io.Writer) !void {
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(allocator);
    var lines = std.mem.splitScalar(u8, config, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, trimmed, "[remote \"") and std.mem.endsWith(u8, trimmed, "\"]")) {
            if (names.items.len >= Repo.max_refs) return error.TooManyRefs;
            try names.append(allocator, trimmed[9 .. trimmed.len - 2]);
        }
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.less);
    var section_buf: [4096]u8 = undefined;
    for (names.items) |name| {
        const section = std.mem.print(&section_buf, "remote \"{s}\"", .{name}) catch continue;
        const fetch_url = config_file.value(config, section, "url") orelse continue;
        const push_url = config_file.value(config, section, "pushurl") orelse fetch_url;
        try output.print("{s}\t{s} (fetch)\n", .{ name, fetch_url });
        try output.print("{s}\t{s} (push)\n", .{ name, push_url });
    }
}

fn lsFilesCommand(repo: Repo, invocation: cli.Invocation, output: *std.Io.Writer) !void {
    const args = invocation.args;
    const quote_path = invocation.quote_path;
    var others = false;
    var ignored_only = false;
    var show_directory = false;
    var unmerged = false;
    var exclude_standard = false;
    var exclude_from: ?[]const u8 = invocation.excludes_file;
    var nul_terminated = false;
    var pathspec_buf: [diff.max_pathspecs][]const u8 = @splat("");
    var pathspec_len: usize = 0;
    var pathspec_args: []const []const u8 = &.{};
    var saw_dash_dash = false;
    for (args, 0..) |arg, i| {
        if (std.mem.eql(u8, arg, "--")) {
            pathspec_args = args[i + 1 ..];
            saw_dash_dash = true;
            break;
        }
        if (std.mem.eql(u8, arg, "--others") or std.mem.eql(u8, arg, "-o")) {
            others = true;
        } else if (std.mem.eql(u8, arg, "--ignored") or std.mem.eql(u8, arg, "-i")) {
            ignored_only = true;
        } else if (std.mem.eql(u8, arg, "--directory")) {
            show_directory = true;
        } else if (std.mem.eql(u8, arg, "-u")) {
            unmerged = true;
        } else if (std.mem.eql(u8, arg, "--exclude-standard")) {
            exclude_standard = true;
        } else if (std.mem.startsWith(u8, arg, "--exclude-from=")) {
            exclude_from = arg["--exclude-from=".len..];
        } else if (std.mem.eql(u8, arg, "-z")) {
            nul_terminated = true;
        } else if (arg[0] != '-') {
            if (pathspec_len >= pathspec_buf.len) return error.TooManyPathspecs;
            pathspec_buf[pathspec_len] = arg;
            pathspec_len += 1;
        }
    }
    if (!saw_dash_dash) pathspec_args = pathspec_buf[0..pathspec_len];
    const pathspecs = try diff.Pathspecs.parseWithLiteral(pathspec_args, invocation.literal_pathspecs);

    if (unmerged) {
        const idx = worktree.indexBorrowed(repo) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer idx.deinit(repo.allocator);
        for (idx.entries) |entry| {
            if (entry.stage == 0) continue;
            if (pathspecs.len > 0 and !try pathspecs.matches(entry.path)) continue;
            try output.print("{o:0>6} {s} {d}\t", .{ entry.mode, objects.formatOid(entry.oid), entry.stage });
            if (nul_terminated) {
                try output.writeAll(entry.path);
                try output.writeByte(0);
            } else {
                try writePathOpts(output, entry.path, quote_path, false);
                try output.writeByte('\n');
            }
        }
        return;
    }

    if (!others) {
        try worktree.streamLsFiles(repo, &pathspecs, nul_terminated, quote_path, output);
        return;
    }

    const idx = worktree.indexBorrowed(repo) catch |err| switch (err) {
        error.FileNotFound => worktree.BorrowedIndex{ .backing = &.{}, .entries = &.{}, .mtime_ns = 0, .root_tree_oid = null },
        else => return err,
    };
    defer idx.deinit(repo.allocator);
    ensureSorted(idx.entries);

    var matcher = try ignore.Matcher.initWithExcludes(repo, exclude_from);
    defer matcher.deinit();
    var results: std.ArrayList([]u8) = .empty;
    defer {
        for (results.items) |path| repo.allocator.free(path);
        results.deinit(repo.allocator);
    }

    var walker = try repo.dir.walk(repo.allocator);
    defer Repo.finishWalk(&walker, repo.io);
    var visited: usize = 0;
    var nested_buf: [4096]u8 = @splat(0);
    while (try walker.next(repo.io)) |entry| {
        visited += 1;
        if (visited > worktree.max_entries) return error.TooManyFiles;
        if (std.ascii.eqlIgnoreCase(entry.basename, ".git")) {
            if (entry.kind == .directory) walker.leave(repo.io);
            continue;
        }
        if (entry.kind != .directory and isTracked(idx.entries, entry.path)) continue;
        if (entry.kind == .directory) {
            if (std.mem.print(&nested_buf, "{s}/.git", .{entry.path})) |nested_git| {
                if (repo.dir.statFile(repo.io, nested_git, .{ .follow_symlinks = false })) |_| {
                    walker.leave(repo.io);
                    continue;
                } else |_| {}
            } else |_| {}
        }
        const is_dir = entry.kind == .directory;
        const is_ign = if (exclude_standard or exclude_from != null)
            try isIgnoredWithAncestors(&matcher, entry.path, is_dir)
        else
            false;
        if (ignored_only) {
            if (is_dir) {
                if (is_ign and show_directory) {
                    walker.leave(repo.io);
                    if (pathspecs.len > 0 and !try pathspecs.matches(entry.path)) continue;
                    if (results.items.len >= worktree.max_entries) return error.TooManyFiles;
                    try results.ensureUnusedCapacity(repo.allocator, 1);
                    const owned = try repo.allocator.print("{s}/", .{entry.path});
                    results.appendAssumeCapacity(owned);
                }
                continue;
            }
            if (!is_ign) continue;
            if (pathspecs.len > 0 and !try pathspecs.matches(entry.path)) continue;
            if (results.items.len >= worktree.max_entries) return error.TooManyFiles;
            try results.ensureUnusedCapacity(repo.allocator, 1);
            const owned = try repo.allocator.dupe(u8, entry.path);
            results.appendAssumeCapacity(owned);
            continue;
        }
        if (is_ign) {
            if (is_dir) walker.leave(repo.io);
            continue;
        }
        if (is_dir) continue;
        if (pathspecs.len > 0 and !try pathspecs.matches(entry.path)) continue;
        if (results.items.len >= worktree.max_entries) return error.TooManyFiles;
        try results.ensureUnusedCapacity(repo.allocator, 1);
        const owned = try repo.allocator.dupe(u8, entry.path);
        results.appendAssumeCapacity(owned);
    }

    std.mem.sort([]u8, results.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.less);

    for (results.items) |path| {
        if (nul_terminated) {
            try output.writeAll(path);
            try output.writeByte(0);
        } else {
            try writePathOpts(output, path, quote_path, false);
            try output.writeByte('\n');
        }
    }
}

fn tagCommand(repo: Repo, args: []const []const u8, output: *std.Io.Writer) !void {
    if (args.len == 0 or (args.len == 1 and (std.mem.eql(u8, args[0], "-l") or std.mem.eql(u8, args[0], "--list")))) {
        const refs = try repo.refsWithPrefix("refs/tags/");
        defer repo.freeRefs(refs);
        sortRefsByName(refs);
        for (refs) |ref| {
            try output.writeAll(ref.name[10..]);
            try output.writeByte('\n');
        }
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[0], "-d")) {
        try mutate.deleteTag(repo, args[1]);
        return;
    }
    if (args.len <= 2 and args[0][0] != '-') {
        const target: ?[]const u8 = if (args.len == 2) args[1] else null;
        try mutate.createTag(repo, args[0], target, false, null);
        return;
    }

    var name: []const u8 = "";
    var message: []const u8 = "";
    var target_rev: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "-a")) {
            i += 1;
            name = args[i];
        } else if (std.mem.eql(u8, args[i], "-m")) {
            i += 1;
            message = args[i];
        } else {
            target_rev = args[i];
        }
    }
    try mutate.createTag(repo, name, target_rev, true, message);
}

fn resolveTreeOid(repo: Repo, rev: []const u8) !objects.Oid {
    var oid = try graph.resolveRev(repo, rev);
    for (0..16) |_| {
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
                if (!std.mem.startsWith(u8, obj.data, "object ") or obj.data.len < 48 or obj.data[47] != '\n') return error.InvalidTag;
                oid = try objects.parseOid(obj.data[7..47]);
            },
            .blob => return error.InvalidTree,
        }
    }
    return error.TagChainTooDeep;
}

fn lsTreeCommand(repo: Repo, invocation: cli.Invocation, output: *std.Io.Writer) !void {
    const args = invocation.args;
    const quote_path = invocation.quote_path;
    var recursive = false;
    var name_only = false;
    var nul_terminated = false;
    var rev: []const u8 = "";
    var pathspec_args: []const []const u8 = &.{};
    for (args, 0..) |arg, i| {
        if (std.mem.eql(u8, arg, "--")) {
            pathspec_args = args[i + 1 ..];
            break;
        }
        if (std.mem.eql(u8, arg, "-r")) {
            recursive = true;
        } else if (std.mem.eql(u8, arg, "--name-only")) {
            name_only = true;
        } else if (std.mem.eql(u8, arg, "-z")) {
            nul_terminated = true;
        } else {
            rev = arg;
        }
    }

    const root_tree = try resolveTreeOid(repo, rev);
    if (pathspec_args.len == 0) {
        try worktree.streamLsTree(repo, root_tree, recursive, name_only, quote_path, nul_terminated, output);
        return;
    }

    const pathspecs = try diff.Pathspecs.parseWithLiteral(pathspec_args, invocation.literal_pathspecs);
    var iter = try worktree.TreeIter.initTree(repo, root_tree);
    defer iter.deinit();
    while (try iter.next()) |entry| {
        if (!recursive and std.mem.findScalar(u8, entry.path, '/') != null) continue;
        if (pathspecs.len > 0 and !try pathspecs.matches(entry.path)) continue;
        if (!name_only) {
            const kind_str: []const u8 = if (entry.mode == 0o40000) "tree" else if (entry.mode == 0o160000) "commit" else "blob";
            try output.print("{o:0>6} {s} {s}\t", .{ entry.mode, kind_str, objects.formatOid(entry.oid) });
        }
        if (nul_terminated) {
            try output.writeAll(entry.path);
            try output.writeByte(0);
        } else {
            try writePathOpts(output, entry.path, quote_path, false);
            try output.writeByte('\n');
        }
    }
}

fn hashSinglePath(repo: Repo, file_path: []const u8, write_object: bool, output: *std.Io.Writer) !void {
    // misra-lint: allow deprecated_api std.fs.path.isAbsolute is current; this is not deprecated std.Io.Dir.path.
    const base_dir = if (std.fs.path.isAbsolute(file_path)) std.Io.Dir.cwd() else repo.dir;
    const file = try base_dir.openFile(repo.io, file_path, .{});
    defer file.close(repo.io);

    const st = try file.stat(repo.io);
    if (st.size > Repo.max_file_bytes) return error.FileTooBig;

    if (write_object) {
        const size_usize = std.math.cast(usize, st.size) orelse return error.FileTooBig;
        const data = try repo.allocator.alloc(u8, size_usize);
        defer repo.allocator.free(data);
        var filled: usize = 0;
        var zero_reads: usize = 0;
        while (filled < data.len) {
            const n = file.readStreaming(repo.io, &.{data[filled..]}) catch |err| switch (err) {
                error.EndOfStream => break,
                else => return err,
            };
            if (n == 0) {
                zero_reads += 1;
                if (zero_reads >= 16) return error.InputOutput;
                continue;
            }
            zero_reads = 0;
            filled += n;
        }
        if (filled != data.len) return error.InputOutput;
        const oid = try repo.storeObject(.blob, data);
        try output.print("{s}\n", .{objects.formatOid(oid)});
        return;
    }

    var header_buf: [64]u8 = undefined;
    const header = try std.mem.print(&header_buf, "blob {d}\x00", .{st.size});
    var sha = std.crypto.hash.Sha1.init(.{});
    sha.update(header);

    var read_buf: [16384]u8 = undefined;
    var total_read: u64 = 0;
    var zero_reads: usize = 0;
    while (total_read <= st.size) {
        const n = file.readStreaming(repo.io, &.{&read_buf}) catch |err| switch (err) {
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
        if (total_read > st.size) return error.FileTooBig;
        sha.update(read_buf[0..n]);
    }
    if (total_read != st.size) return error.InputOutput;
    var digest: objects.Oid = undefined;
    sha.final(&digest);
    try output.print("{s}\n", .{objects.formatOid(digest)});
}

fn hashObjectCommand(repo: Repo, args: []const []const u8, output: *std.Io.Writer) !void {
    if (args.len == 1 and std.mem.eql(u8, args[0], "--stdin-paths")) {
        const stdin = std.Io.File.stdin();
        const bytes = try readBoundedFile(repo.allocator, repo.io, stdin, 16 * 1024 * 1024);
        defer repo.allocator.free(bytes);
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        var count: usize = 0;
        while (lines.next()) |raw| {
            const trimmed = std.mem.trimEnd(u8, raw, "\r");
            if (trimmed.len == 0) continue;
            count += 1;
            if (count > max_batch_check_lines) return error.TooManyObjects;
            var unq_buf: [4096]u8 = undefined;
            const path = if (trimmed.len >= 2 and trimmed[0] == '"' and trimmed[trimmed.len - 1] == '"')
                try unquoteCPath(trimmed[1 .. trimmed.len - 1], &unq_buf)
            else
                trimmed;
            try hashSinglePath(repo, path, false, output);
        }
        return;
    }

    var write_object = false;
    var file_path: []const u8 = "";
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "-w")) {
            write_object = true;
        } else {
            file_path = arg;
        }
    }
    try hashSinglePath(repo, file_path, write_object, output);
}

fn unquoteCPath(quoted: []const u8, buf: *[4096]u8) ![]const u8 {
    var out_len: usize = 0;
    var i: usize = 0;
    while (i < quoted.len) {
        if (out_len >= buf.len) return error.InvalidPath;
        if (quoted[i] == '\\' and i + 1 < quoted.len) {
            i += 1;
            switch (quoted[i]) {
                '\\', '"' => {
                    buf[out_len] = quoted[i];
                    out_len += 1;
                    i += 1;
                },
                'n' => {
                    buf[out_len] = '\n';
                    out_len += 1;
                    i += 1;
                },
                't' => {
                    buf[out_len] = '\t';
                    out_len += 1;
                    i += 1;
                },
                'r' => {
                    buf[out_len] = '\r';
                    out_len += 1;
                    i += 1;
                },
                'a' => {
                    buf[out_len] = 0x07;
                    out_len += 1;
                    i += 1;
                },
                'b' => {
                    buf[out_len] = 0x08;
                    out_len += 1;
                    i += 1;
                },
                'f' => {
                    buf[out_len] = 0x0c;
                    out_len += 1;
                    i += 1;
                },
                'v' => {
                    buf[out_len] = 0x0b;
                    out_len += 1;
                    i += 1;
                },
                '0'...'7' => {
                    if (i + 3 <= quoted.len) {
                        const oct = std.fmt.parseInt(u8, quoted[i .. i + 3], 8) catch return error.InvalidPath;
                        buf[out_len] = oct;
                        out_len += 1;
                        i += 3;
                    } else return error.InvalidPath;
                },
                else => {
                    buf[out_len] = quoted[i];
                    out_len += 1;
                    i += 1;
                },
            }
        } else {
            buf[out_len] = quoted[i];
            out_len += 1;
            i += 1;
        }
    }
    return buf[0..out_len];
}

fn switchCommand(repo: Repo, args: []const []const u8) !void {
    var detach = false;
    var create_branch: ?[]const u8 = null;
    var target: ?[]const u8 = null;
    var after_dash = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (!after_dash and std.mem.eql(u8, arg, "--")) {
            after_dash = true;
            continue;
        }
        if (after_dash) {
            target = arg;
            continue;
        }
        if (std.mem.eql(u8, arg, "-q") or std.mem.eql(u8, arg, "--quiet")) continue;
        if (std.mem.eql(u8, arg, "--detach")) {
            detach = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "-c")) {
            i += 1;
            create_branch = args[i];
            continue;
        }
        target = arg;
    }
    if (create_branch) |name| {
        try mutate.checkoutNewBranch(repo, name, target);
        return;
    }
    const target_name = target orelse return error.InvalidArguments;
    if (!detach) {
        var branch_buf: [4096]u8 = undefined;
        const target_branch = std.mem.print(&branch_buf, "refs/heads/{s}", .{target_name}) catch return error.InvalidRef;
        const current = try repo.head();
        defer if (current) |name| repo.allocator.free(name);
        const already_current = if (current) |name| std.mem.eql(u8, name, target_branch) else false;
        if (!already_current and try checkedOutElsewhere(repo, target_branch)) return error.BranchInUse;
    }
    try mutate.checkoutWithOptions(repo, target_name, detach, false);
}

fn symbolicRefCommand(repo: Repo, args: []const []const u8, output: *std.Io.Writer) !u8 {
    var quiet = false;
    var short = false;
    var ref_name: []const u8 = "";
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "-q") or std.mem.eql(u8, arg, "--quiet")) {
            quiet = true;
        } else if (std.mem.eql(u8, arg, "--short")) {
            short = true;
        } else {
            ref_name = arg;
        }
    }
    if (!Repo.validPath(ref_name)) return if (quiet) 1 else error.InvalidRef;
    const data = repo.read(ref_name) catch |err| switch (err) {
        error.FileNotFound => return if (quiet) 1 else error.NotSymbolicRef,
        else => return err,
    };
    defer repo.allocator.free(data);
    if (!std.mem.startsWith(u8, data, "ref: ")) {
        return if (quiet) 1 else error.NotSymbolicRef;
    }
    const target = std.mem.trimEnd(u8, data[5..], "\r\n");
    const display_target = if (short and std.mem.startsWith(u8, target, "refs/heads/"))
        target[11..]
    else if (short and std.mem.startsWith(u8, target, "refs/remotes/"))
        target[13..]
    else
        target;
    try output.print("{s}\n", .{display_target});
    return 0;
}

fn isZeroHexOid(s: []const u8) bool {
    if (s.len != 40) return false;
    for (s) |byte| {
        if (byte != '0') return false;
    }
    return true;
}

fn applySingleRefUpdate(
    repo: Repo,
    no_deref: bool,
    is_delete: bool,
    ref_input: []const u8,
    new_spec: ?[]const u8,
    old_spec: ?[]const u8,
) !void {
    if (!std.mem.eql(u8, ref_input, "HEAD") and !(std.mem.startsWith(u8, ref_input, "refs/") and Repo.validRef(ref_input))) {
        return error.InvalidRef;
    }

    var target_buf: [4096]u8 = @splat(0);
    if (ref_input.len > target_buf.len) return error.InvalidRef;
    @memcpy(target_buf[0..ref_input.len], ref_input);
    var target_len: usize = ref_input.len;

    if (!no_deref) {
        for (0..8) |_| {
            const cur = repo.read(target_buf[0..target_len]) catch |err| switch (err) {
                error.FileNotFound => break,
                else => return err,
            };
            defer repo.allocator.free(cur);
            if (!std.mem.startsWith(u8, cur, "ref: ")) break;
            const next_ref = std.mem.trimEnd(u8, cur[5..], "\r\n");
            if (!Repo.validRef(next_ref) or next_ref.len > target_buf.len) return error.InvalidRef;
            @memcpy(target_buf[0..next_ref.len], next_ref);
            target_len = next_ref.len;
        } else return error.InvalidRef;
    }
    const target_ref = target_buf[0..target_len];

    if (old_spec) |old| {
        if (old.len > 0) {
            if (isZeroHexOid(old)) {
                if (repo.resolveExactRef(target_ref)) |_| {
                    return error.RefMismatch;
                } else |err| switch (err) {
                    error.UnknownRef, error.InvalidRef => {},
                    else => return err,
                }
            } else {
                const expected_old = try graph.resolveRev(repo, old);
                const current_oid = repo.resolveExactRef(target_ref) catch |err| switch (err) {
                    error.UnknownRef, error.InvalidRef => return error.RefMismatch,
                    else => return err,
                };
                if (!std.mem.eql(u8, &current_oid, &expected_old)) return error.RefMismatch;
            }
        }
    }

    if (is_delete) {
        try repo.deleteRef(target_ref);
        return;
    }

    const new_oid = try graph.resolveRev(repo, new_spec orelse return error.InvalidArguments);
    var oid_buf: [41]u8 = undefined;
    try repo.write(target_ref, try std.mem.print(&oid_buf, "{s}\n", .{objects.formatOid(new_oid)}));
}

fn updateRefCommand(repo: Repo, args: []const []const u8) !void {
    var stdin_mode = false;
    var nul_mode = false;
    var no_deref = false;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--stdin")) stdin_mode = true;
        if (std.mem.eql(u8, arg, "-z")) nul_mode = true;
        if (std.mem.eql(u8, arg, "--no-deref")) no_deref = true;
    }
    if (stdin_mode) {
        const BatchOp = struct {
            is_delete: bool,
            ref_name: []const u8,
            new_val: ?[]const u8,
            old_val: ?[]const u8,
        };
        const stdin = std.Io.File.stdin();
        const bytes = try readBoundedFile(repo.allocator, repo.io, stdin, 16 * 1024 * 1024);
        defer repo.allocator.free(bytes);
        var ops: std.ArrayList(BatchOp) = .empty;
        defer ops.deinit(repo.allocator);

        if (nul_mode) {
            var pos: usize = 0;
            while (pos < bytes.len) {
                if (ops.items.len >= Repo.max_refs) return error.TooManyRefs;
                const end_cmd = std.mem.findScalarPos(u8, bytes, pos, 0) orelse bytes.len;
                const cmd_tok = bytes[pos..end_cmd];
                pos = if (end_cmd < bytes.len) end_cmd + 1 else bytes.len;
                if (cmd_tok.len == 0) continue;
                const sp = std.mem.findScalar(u8, cmd_tok, ' ') orelse return error.InvalidArguments;
                const verb = cmd_tok[0..sp];
                const ref_name = cmd_tok[sp + 1 ..];
                if (std.mem.eql(u8, verb, "update")) {
                    const end_new = std.mem.findScalarPos(u8, bytes, pos, 0) orelse return error.InvalidArguments;
                    const new_val = bytes[pos..end_new];
                    pos = end_new + 1;
                    const end_old = std.mem.findScalarPos(u8, bytes, pos, 0) orelse bytes.len;
                    const old_val = bytes[pos..end_old];
                    pos = if (end_old < bytes.len) end_old + 1 else bytes.len;
                    try ops.append(repo.allocator, .{
                        .is_delete = false,
                        .ref_name = ref_name,
                        .new_val = new_val,
                        .old_val = if (old_val.len > 0) old_val else null,
                    });
                } else if (std.mem.eql(u8, verb, "create")) {
                    const end_new = std.mem.findScalarPos(u8, bytes, pos, 0) orelse bytes.len;
                    const new_val = bytes[pos..end_new];
                    pos = if (end_new < bytes.len) end_new + 1 else bytes.len;
                    try ops.append(repo.allocator, .{
                        .is_delete = false,
                        .ref_name = ref_name,
                        .new_val = new_val,
                        .old_val = "0000000000000000000000000000000000000000",
                    });
                } else if (std.mem.eql(u8, verb, "delete")) {
                    const end_old = std.mem.findScalarPos(u8, bytes, pos, 0) orelse bytes.len;
                    const old_val = bytes[pos..end_old];
                    pos = if (end_old < bytes.len) end_old + 1 else bytes.len;
                    try ops.append(repo.allocator, .{
                        .is_delete = true,
                        .ref_name = ref_name,
                        .new_val = null,
                        .old_val = if (old_val.len > 0) old_val else null,
                    });
                } else {
                    return error.InvalidArguments;
                }
            }
        } else {
            var lines = std.mem.splitScalar(u8, bytes, '\n');
            while (lines.next()) |raw_line| {
                const line = std.mem.trim(u8, raw_line, " \t\r");
                if (line.len == 0) continue;
                if (ops.items.len >= Repo.max_refs) return error.TooManyRefs;
                var toks = std.mem.tokenizeScalar(u8, line, ' ');
                const verb = toks.next() orelse continue;
                const ref_name = toks.next() orelse return error.InvalidArguments;
                if (std.mem.eql(u8, verb, "update")) {
                    const new_val = toks.next() orelse return error.InvalidArguments;
                    const old_val = toks.next();
                    try ops.append(repo.allocator, .{
                        .is_delete = false,
                        .ref_name = ref_name,
                        .new_val = new_val,
                        .old_val = old_val,
                    });
                } else if (std.mem.eql(u8, verb, "create")) {
                    const new_val = toks.next() orelse return error.InvalidArguments;
                    try ops.append(repo.allocator, .{
                        .is_delete = false,
                        .ref_name = ref_name,
                        .new_val = new_val,
                        .old_val = "0000000000000000000000000000000000000000",
                    });
                } else if (std.mem.eql(u8, verb, "delete")) {
                    const old_val = toks.next();
                    try ops.append(repo.allocator, .{
                        .is_delete = true,
                        .ref_name = ref_name,
                        .new_val = null,
                        .old_val = old_val,
                    });
                } else {
                    return error.InvalidArguments;
                }
            }
        }

        // Phase 1: Validate all CAS preconditions before mutating any ref,
        // tracking intra-batch state for multi-op updates to the same ref.
        const zero_oid: objects.Oid = @splat(0);
        var simulated: std.StringHashMapUnmanaged(?objects.Oid) = .empty;
        defer {
            var sit = simulated.keyIterator();
            while (sit.next()) |k| repo.allocator.free(k.*);
            simulated.deinit(repo.allocator);
        }
        for (ops.items) |op| {
            if (!std.mem.eql(u8, op.ref_name, "HEAD") and !(std.mem.startsWith(u8, op.ref_name, "refs/") and Repo.validRef(op.ref_name))) {
                return error.InvalidRef;
            }
            var target_buf: [4096]u8 = @splat(0);
            if (op.ref_name.len > target_buf.len) return error.InvalidRef;
            @memcpy(target_buf[0..op.ref_name.len], op.ref_name);
            var target_len: usize = op.ref_name.len;
            if (!no_deref) {
                for (0..8) |_| {
                    const cur = repo.read(target_buf[0..target_len]) catch |err| switch (err) {
                        error.FileNotFound => break,
                        else => return err,
                    };
                    defer repo.allocator.free(cur);
                    if (!std.mem.startsWith(u8, cur, "ref: ")) break;
                    const next_ref = std.mem.trimEnd(u8, cur[5..], "\r\n");
                    if (!Repo.validRef(next_ref) or next_ref.len > target_buf.len) return error.InvalidRef;
                    @memcpy(target_buf[0..next_ref.len], next_ref);
                    target_len = next_ref.len;
                } else return error.InvalidRef;
            }
            const target_ref = target_buf[0..target_len];

            const resolved_new: ?objects.Oid = if (op.new_val) |nv|
                try graph.resolveRev(repo, nv)
            else
                null;
            if (op.old_val) |ov| {
                const expected_old: objects.Oid = if (isZeroHexOid(ov))
                    zero_oid
                else
                    try graph.resolveRev(repo, ov);
                const current: ?objects.Oid = if (simulated.get(target_ref)) |sim_val|
                    sim_val
                else
                    (repo.resolveExactRef(target_ref) catch |err| switch (err) {
                        error.UnknownRef, error.InvalidRef => null,
                        else => return err,
                    });
                if (std.mem.eql(u8, &expected_old, &zero_oid)) {
                    if (current != null) return error.RefMismatch;
                } else {
                    const cur = current orelse return error.RefMismatch;
                    if (!std.mem.eql(u8, &cur, &expected_old)) return error.RefMismatch;
                }
            }
            const gop = try simulated.getOrPut(repo.allocator, target_ref);
            if (!gop.found_existing) {
                errdefer _ = simulated.remove(target_ref);
                gop.key_ptr.* = try repo.allocator.dupe(u8, target_ref);
            }
            gop.value_ptr.* = if (op.is_delete) null else resolved_new;
        }

        // Phase 2: Apply all validated operations.
        for (ops.items) |op| {
            try applySingleRefUpdate(repo, no_deref, op.is_delete, op.ref_name, op.new_val, op.old_val);
        }
        return;
    }

    var is_delete = false;
    var pos: [3][]const u8 = @splat("");
    var pos_count: usize = 0;
    var idx: usize = 0;
    while (idx < args.len) : (idx += 1) {
        const arg = args[idx];
        if (std.mem.eql(u8, arg, "--no-deref")) {
            no_deref = true;
        } else if (std.mem.eql(u8, arg, "-d")) {
            is_delete = true;
        } else if (std.mem.eql(u8, arg, "-m")) {
            idx += 1;
            if (idx >= args.len) return error.InvalidArguments;
        } else {
            if (pos_count >= 3) return error.InvalidArguments;
            pos[pos_count] = arg;
            pos_count += 1;
        }
    }
    if (is_delete) {
        if (pos_count < 1 or pos_count > 2) return error.InvalidArguments;
        try applySingleRefUpdate(repo, no_deref, true, pos[0], null, if (pos_count == 2) pos[1] else null);
    } else {
        if (pos_count < 2 or pos_count > 3) return error.InvalidArguments;
        try applySingleRefUpdate(repo, no_deref, false, pos[0], pos[1], if (pos_count == 3) pos[2] else null);
    }
}

fn matchesAnyPattern(name: []const u8, patterns: []const []const u8) !bool {
    if (patterns.len == 0) return true;
    for (patterns) |pattern| {
        if (try ignore.matches(pattern, name)) return true;
    }
    return false;
}

fn branchCommand(repo: Repo, args: []const []const u8, output: *std.Io.Writer) !void {
    if (args.len == 1 and std.mem.eql(u8, args[0], "--show-current")) {
        const current = try repo.head();
        defer if (current) |name| repo.allocator.free(name);
        if (current) |name| {
            if (std.mem.startsWith(u8, name, "refs/heads/")) {
                try output.print("{s}\n", .{name[11..]});
            }
        }
        return;
    }
    if (args.len >= 1 and (std.mem.eql(u8, args[0], "--set-upstream-to") or std.mem.startsWith(u8, args[0], "--set-upstream-to="))) {
        const upstream = if (std.mem.startsWith(u8, args[0], "--set-upstream-to="))
            args[0]["--set-upstream-to=".len..]
        else
            args[1];
        const branch_arg: ?[]const u8 = if (std.mem.startsWith(u8, args[0], "--set-upstream-to="))
            (if (args.len >= 2) args[1] else null)
        else
            (if (args.len >= 3) args[2] else null);
        const current_head = if (branch_arg == null) try repo.head() else null;
        defer if (current_head) |h| repo.allocator.free(h);
        const branch_name = branch_arg orelse blk: {
            const h = current_head orelse return error.InvalidRef;
            if (!std.mem.startsWith(u8, h, "refs/heads/")) return error.InvalidRef;
            break :blk h[11..];
        };
        const slash = std.mem.findScalar(u8, upstream, '/') orelse return error.InvalidRef;
        const remote_name = upstream[0..slash];
        const remote_branch = upstream[slash + 1 ..];
        var merge_buf: [4096]u8 = undefined;
        const merge_ref = std.mem.print(&merge_buf, "refs/heads/{s}", .{remote_branch}) catch return error.InvalidRef;
        try transport.setBranchUpstream(repo, branch_name, remote_name, merge_ref);
        return;
    }
    if (args.len == 3 and std.mem.eql(u8, args[0], "--track")) {
        const branch_name = args[1];
        const remote_ref = args[2];
        const target_oid = try graph.resolveRev(repo, remote_ref);
        var ref_buf: [4096]u8 = undefined;
        const full_ref = std.mem.print(&ref_buf, "refs/heads/{s}", .{branch_name}) catch return error.InvalidRef;
        if (!Repo.validRef(full_ref)) return error.InvalidRef;
        var oid_buf: [41]u8 = undefined;
        try repo.write(full_ref, try std.mem.print(&oid_buf, "{s}\n", .{objects.formatOid(target_oid)}));
        const trimmed_remote = if (std.mem.startsWith(u8, remote_ref, "refs/remotes/")) remote_ref[13..] else remote_ref;
        if (std.mem.findScalar(u8, trimmed_remote, '/')) |slash| {
            var merge_buf: [4096]u8 = undefined;
            const merge_ref = std.mem.print(&merge_buf, "refs/heads/{s}", .{trimmed_remote[slash + 1 ..]}) catch return error.InvalidRef;
            try transport.setBranchUpstream(repo, branch_name, trimmed_remote[0..slash], merge_ref);
        }
        return;
    }
    if (args.len > 0 and (std.mem.eql(u8, args[0], "-d") or std.mem.eql(u8, args[0], "-D"))) {
        const force = std.mem.eql(u8, args[0], "-D");
        var rest = args[1..];
        if (rest.len > 0 and std.mem.eql(u8, rest[0], "--")) rest = rest[1..];
        for (rest) |name| {
            try mutate.deleteBranch(repo, name, force);
        }
        return;
    }
    if (args.len > 0 and std.mem.eql(u8, args[0], "-m")) {
        var rest = args[1..];
        if (rest.len > 0 and std.mem.eql(u8, rest[0], "--")) rest = rest[1..];
        if (rest.len == 1) {
            try mutate.renameBranch(repo, null, rest[0]);
        } else {
            try mutate.renameBranch(repo, rest[0], rest[1]);
        }
        return;
    }

    var show_all = false;
    var show_remotes = false;
    var short_format = false;
    var patterns: []const []const u8 = &.{};
    for (args, 0..) |arg, i| {
        if (std.mem.eql(u8, arg, "--")) {
            patterns = args[i + 1 ..];
            break;
        }
        if (std.mem.eql(u8, arg, "-a") or std.mem.eql(u8, arg, "--all")) show_all = true;
        if (std.mem.eql(u8, arg, "-r") or std.mem.eql(u8, arg, "--remotes")) show_remotes = true;
        if (std.mem.eql(u8, arg, "--format=%(refname:short)")) short_format = true;
    }

    const refs = try repo.refs();
    defer repo.freeRefs(refs);
    sortRefsByName(refs);

    if (short_format) {
        for (refs) |ref| {
            if (!std.mem.startsWith(u8, ref.name, "refs/heads/")) continue;
            const short_name = ref.name[11..];
            if (!try matchesAnyPattern(short_name, patterns)) continue;
            try output.print("{s}\n", .{short_name});
        }
        return;
    }

    if (!show_remotes or show_all) {
        const current = try repo.head();
        defer if (current) |name| repo.allocator.free(name);
        var worktree_heads = try collectWorktreeHeads(repo);
        defer freeWorktreeHeads(repo.allocator, &worktree_heads);
        if (current == null and patterns.len == 0) {
            const label = try detachedLabel(repo);
            defer repo.allocator.free(label.name);
            try output.print("* (HEAD detached {s} {s})\n", .{ if (label.at) "at" else "from", label.name });
        }
        for (refs) |ref| {
            if (!std.mem.startsWith(u8, ref.name, "refs/heads/")) continue;
            const short_name = ref.name[11..];
            if (!try matchesAnyPattern(short_name, patterns)) continue;
            const selected = if (current) |name| std.mem.eql(u8, name, ref.name) else false;
            const prefix: []const u8 = if (selected) "* " else if (worktree_heads.contains(ref.name)) "+ " else "  ";
            try output.print("{s}{s}\n", .{ prefix, short_name });
        }
    }
    if (show_all or show_remotes) {
        const symrefs = try collectSymRefs(repo);
        defer freeSymRefs(repo.allocator, symrefs);
        var ri: usize = 0;
        var si: usize = 0;
        while (ri < refs.len or si < symrefs.len) {
            while (ri < refs.len and !std.mem.startsWith(u8, refs[ri].name, "refs/remotes/")) ri += 1;
            while (si < symrefs.len and !std.mem.startsWith(u8, symrefs[si].name, "refs/remotes/")) si += 1;
            if (ri >= refs.len and si >= symrefs.len) break;
            const take_sym = if (ri >= refs.len)
                true
            else if (si >= symrefs.len)
                false
            else
                std.mem.order(u8, symrefs[si].name, refs[ri].name) == .lt;
            if (take_sym) {
                const sr = symrefs[si];
                si += 1;
                const short_name = sr.name[13..];
                if (!try matchesAnyPattern(short_name, patterns)) continue;
                const target = if (std.mem.startsWith(u8, sr.target, "refs/remotes/")) sr.target[13..] else sr.target;
                if (show_all) {
                    try output.print("  remotes/{s} -> {s}\n", .{ short_name, target });
                } else {
                    try output.print("  {s} -> {s}\n", .{ short_name, target });
                }
            } else {
                const ref = refs[ri];
                ri += 1;
                const short_name = ref.name[13..];
                if (!try matchesAnyPattern(short_name, patterns)) continue;
                if (show_all) {
                    try output.print("  remotes/{s}\n", .{short_name});
                } else {
                    try output.print("  {s}\n", .{short_name});
                }
            }
        }
    }
}

fn fetchCommand(repo: Repo, invocation: cli.Invocation, output: *std.Io.Writer) !void {
    const config = try repo.read("config");
    defer repo.allocator.free(config);
    var remote_name: []const u8 = "origin";
    var has_remote = false;
    var prune = false;
    var all = false;
    var dry_run = false;
    var porcelain = false;
    var force = false;
    var no_tags = false;
    var after_dash = false;
    var refspecs: std.ArrayList([]const u8) = .empty;
    defer refspecs.deinit(repo.allocator);
    for (invocation.args) |arg| {
        if (!after_dash and std.mem.eql(u8, arg, "--")) {
            after_dash = true;
            continue;
        }
        if (after_dash or arg[0] != '-') {
            if (!has_remote) {
                remote_name = arg;
                has_remote = true;
            } else {
                try refspecs.append(repo.allocator, arg);
            }
            continue;
        }
        if (std.mem.eql(u8, arg, "--prune") or std.mem.eql(u8, arg, "-p")) prune = true;
        if (std.mem.eql(u8, arg, "--all")) all = true;
        if (std.mem.eql(u8, arg, "--dry-run")) dry_run = true;
        if (std.mem.eql(u8, arg, "--porcelain")) porcelain = true;
        if (std.mem.eql(u8, arg, "--force") or std.mem.eql(u8, arg, "-f")) force = true;
        if (std.mem.eql(u8, arg, "--no-tags")) no_tags = true;
    }
    const fetch_opts: transport.FetchOptions = .{
        .prune = prune,
        .dry_run = dry_run,
        .porcelain = porcelain,
        .force = force,
        .no_tags = no_tags,
        .refspecs = refspecs.items,
        .output = output,
    };
    if (all) {
        var lines = std.mem.splitScalar(u8, config, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (!std.mem.startsWith(u8, line, "[remote \"") or !std.mem.endsWith(u8, line, "\"]")) continue;
            const name = line[9 .. line.len - 2];
            const raw_url = config_file.value(config, line[1 .. line.len - 1], "url") orelse return error.UnknownRemote;
            const url = try rewriteUrlInsteadOf(repo.allocator, invocation, raw_url);
            defer repo.allocator.free(url);
            try transport.fetchWithOptions(repo, url, name, fetch_opts);
        }
        return;
    }
    var section_buf: [4096]u8 = @splat(0);
    const section = std.mem.print(&section_buf, "remote \"{s}\"", .{remote_name}) catch return error.UnknownRemote;
    const raw_url = config_file.value(config, section, "url") orelse return error.UnknownRemote;
    const url = try rewriteUrlInsteadOf(repo.allocator, invocation, raw_url);
    defer repo.allocator.free(url);
    try transport.fetchWithOptions(repo, url, remote_name, fetch_opts);
}

fn checkoutCommand(repo: Repo, args: []const []const u8) !void {
    var force = false;
    var detach = false;
    var track = false;
    var new_branch: ?[]const u8 = null;
    var target: ?[]const u8 = null;
    var restore_paths: []const []const u8 = &.{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--")) {
            restore_paths = args[i + 1 ..];
            break;
        }
        if (std.mem.eql(u8, arg, "-q") or std.mem.eql(u8, arg, "--quiet") or std.mem.eql(u8, arg, "--no-track")) continue;
        if (std.mem.eql(u8, arg, "--track")) {
            track = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "-f") or std.mem.eql(u8, arg, "--force")) {
            force = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--detach")) {
            detach = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "-b")) {
            i += 1;
            new_branch = args[i];
            continue;
        }
        target = arg;
    }
    if (restore_paths.len > 0) {
        if (restore_paths.len == 1 and std.mem.eql(u8, restore_paths[0], ".")) {
            try mutate.restore(repo);
            return;
        }
        try stage.restore(repo, false, restore_paths);
        return;
    }
    if (new_branch) |name| {
        try mutate.checkoutNewBranch(repo, name, target);
        if (track) {
            if (target) |base_ref| {
                const trimmed = if (std.mem.startsWith(u8, base_ref, "refs/remotes/"))
                    base_ref["refs/remotes/".len..]
                else
                    base_ref;
                if (std.mem.findScalar(u8, trimmed, '/')) |slash| {
                    const remote_name = trimmed[0..slash];
                    const remote_branch = trimmed[slash + 1 ..];
                    var merge_buf: [4096]u8 = @splat(0);
                    const merge_ref = std.mem.print(&merge_buf, "refs/heads/{s}", .{remote_branch}) catch return error.InvalidRef;
                    try transport.setBranchUpstream(repo, name, remote_name, merge_ref);
                }
            }
        }
        return;
    }
    const target_name = target orelse return error.InvalidArguments;
    if (!detach) {
        var branch_buf: [4096]u8 = @splat(0);
        const target_branch = std.mem.print(&branch_buf, "refs/heads/{s}", .{target_name}) catch return error.InvalidRef;
        const current = try repo.head();
        defer if (current) |name| repo.allocator.free(name);
        const already_current = if (current) |name| std.mem.eql(u8, name, target_branch) else false;
        if (!already_current and try checkedOutElsewhere(repo, target_branch)) return error.BranchInUse;
    }
    try mutate.checkoutWithOptions(repo, target_name, detach, force);
}

fn pullCommand(repo: Repo, invocation: cli.Invocation) !u8 {
    const args = invocation.args;
    const config = try repo.read("config");
    defer repo.allocator.free(config);
    const head = try repo.head() orelse return error.DetachedHead;
    defer repo.allocator.free(head);
    var tracking_buf: [4096]u8 = undefined;
    const tracking_section = std.mem.print(&tracking_buf, "branch \"{s}\"", .{head[11..]}) catch return error.InvalidConfig;
    var remote_name: []const u8 = config_file.value(config, tracking_section, "remote") orelse "origin";
    const merge_ref = config_file.value(config, tracking_section, "merge");
    const tracking_branch = if (merge_ref) |ref| (if (std.mem.startsWith(u8, ref, "refs/heads/")) ref[11..] else return error.InvalidConfig) else head[11..];
    var rebase_mode = false;
    var ref_name: ?[]const u8 = null;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--rebase")) {
            rebase_mode = true;
        } else if (arg[0] != '-') {
            if (ref_name == null) {
                remote_name = arg;
                ref_name = "";
            } else {
                ref_name = arg;
            }
        }
    }
    var branch_ref_buf: [4096]u8 = undefined;
    const target_branch = if (ref_name) |ref| (if (ref.len > 0) ref else tracking_branch) else tracking_branch;
    const target_spec = if (std.mem.eql(u8, remote_name, ".")) blk: {
        if (std.mem.startsWith(u8, target_branch, "refs/")) break :blk target_branch;
        break :blk std.mem.print(&branch_ref_buf, "refs/heads/{s}", .{target_branch}) catch return error.InvalidRef;
    } else blk: {
        var remote_buf: [4096]u8 = undefined;
        const remote_section = std.mem.print(&remote_buf, "remote \"{s}\"", .{remote_name}) catch return error.UnknownRemote;
        const raw_url = config_file.value(config, remote_section, "url") orelse return error.UnknownRemote;
        const url = try rewriteUrlInsteadOf(repo.allocator, invocation, raw_url);
        defer repo.allocator.free(url);
        try transport.fetch(repo, url, remote_name, false);
        if (std.mem.startsWith(u8, target_branch, "refs/heads/")) {
            break :blk std.mem.print(&branch_ref_buf, "refs/remotes/{s}/{s}", .{ remote_name, target_branch[11..] }) catch return error.InvalidRef;
        }
        if (std.mem.startsWith(u8, target_branch, "refs/")) break :blk target_branch;
        break :blk std.mem.print(&branch_ref_buf, "refs/remotes/{s}/{s}", .{ remote_name, target_branch }) catch return error.InvalidRef;
    };
    const target = try repo.resolve(target_spec);
    const current = try repo.resolve("HEAD");
    if (try graph.contains(repo, target, current)) return 0;
    if (try graph.contains(repo, current, target)) {
        try mutate.reset(repo, target, false, true);
        return 0;
    }
    if (rebase_mode) {
        const outcome = try merge.replayLinear(repo, target);
        return if (outcome == .conflicted) 1 else 0;
    }
    const outcome = try merge.merge(repo, target_spec, .normal, null);
    return if (outcome == .conflicted) 1 else 0;
}

fn diffCommand(repo: Repo, invocation: cli.Invocation, output: *std.Io.Writer) !u8 {
    const args = invocation.args;
    var revs: [2][]const u8 = @splat("");
    var rev_count: usize = 0;
    var pathspec_args: []const []const u8 = &.{};
    var opts: diff.DiffOptions = .{ .quote_path = invocation.quote_path };
    var filter_unmerged = false;
    var no_index = false;
    var after_end_of_options = false;
    for (args, 0..) |arg, i| {
        if (std.mem.eql(u8, arg, "--")) {
            pathspec_args = args[i + 1 ..];
            break;
        }
        if (after_end_of_options) {
            if (rev_count >= 2) return error.InvalidArguments;
            revs[rev_count] = arg;
            rev_count += 1;
            continue;
        }
        if (std.mem.eql(u8, arg, "--end-of-options")) {
            after_end_of_options = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--cached") or std.mem.eql(u8, arg, "--staged")) {
            opts.cached = true;
        } else if (std.mem.eql(u8, arg, "--stat")) {
            opts.mode = .stat;
        } else if (std.mem.eql(u8, arg, "--shortstat")) {
            opts.mode = .shortstat;
        } else if (std.mem.eql(u8, arg, "--numstat")) {
            opts.mode = .numstat;
        } else if (std.mem.eql(u8, arg, "--raw")) {
            opts.mode = .raw;
        } else if (std.mem.eql(u8, arg, "--patch")) {
            opts.mode = .patch;
        } else if (std.mem.eql(u8, arg, "--quiet")) {
            opts.quiet = true;
        } else if (std.mem.eql(u8, arg, "-z")) {
            opts.nul_terminated = true;
        } else if (std.mem.eql(u8, arg, "--no-abbrev")) {
            opts.no_abbrev = true;
        } else if (std.mem.eql(u8, arg, "-w")) {
            opts.ignore_all_space = true;
        } else if (std.mem.eql(u8, arg, "--no-index")) {
            no_index = true;
        } else if (std.mem.eql(u8, arg, "--name-only")) {
            opts.mode = .name_only;
        } else if (std.mem.eql(u8, arg, "--name-status")) {
            opts.mode = .name_status;
        } else if (std.mem.eql(u8, arg, "--diff-filter=U")) {
            filter_unmerged = true;
        } else if (std.mem.eql(u8, arg, "--diff-filter=R") or std.mem.eql(u8, arg, "--diff-filter=RC")) {
            opts.filter_renames_only = true;
            opts.detect_renames = true;
        } else if (std.mem.eql(u8, arg, "-M")) {
            opts.detect_renames = true;
        } else if (std.mem.eql(u8, arg, "--no-renames")) {
            opts.detect_renames = false;
        } else if (std.mem.eql(u8, arg, "--no-color") or
            std.mem.eql(u8, arg, "--no-ext-diff") or
            std.mem.eql(u8, arg, "--no-textconv") or
            std.mem.eql(u8, arg, "--src-prefix=a/") or
            std.mem.eql(u8, arg, "--dst-prefix=b/"))
        {
            continue;
        } else if (arg[0] != '-') {
            if (rev_count >= 2) return error.InvalidArguments;
            revs[rev_count] = arg;
            rev_count += 1;
        }
    }
    if (no_index) {
        var target_file: ?[]const u8 = null;
        if (rev_count == 2 and std.mem.eql(u8, revs[0], "/dev/null")) {
            target_file = revs[1];
        } else if (rev_count == 1 and std.mem.eql(u8, revs[0], "/dev/null") and pathspec_args.len == 1) {
            target_file = pathspec_args[0];
        } else if (rev_count == 0 and pathspec_args.len == 2 and std.mem.eql(u8, pathspec_args[0], "/dev/null")) {
            target_file = pathspec_args[1];
        }
        const path = target_file orelse return error.InvalidArguments;
        const has_diff = try diff.diffNoIndex(repo, path, opts.quote_path, output);
        return if (has_diff) 1 else 0;
    }
    if (filter_unmerged) {
        try merge.unmergedPaths(repo, opts.nul_terminated, output);
        return 0;
    }
    var range_buf: [cli.max_arg_bytes * 2 + 2]u8 = @splat(0);
    const rev_arg: ?[]const u8 = switch (rev_count) {
        0 => null,
        1 => revs[0],
        2 => std.mem.print(&range_buf, "{s}..{s}", .{ revs[0], revs[1] }) catch return error.InvalidArguments,
        else => return error.InvalidArguments,
    };
    const pathspecs = try diff.Pathspecs.parseWithLiteral(pathspec_args, invocation.literal_pathspecs);
    const has_diff = diff.runDiff(repo, rev_arg, &pathspecs, opts, output) catch |err| {
        if (err == error.UnknownRef) {
            if (rev_arg) |ra| {
                std.debug.print("fatal: ambiguous argument '{s}': unknown revision or path not in the working tree.\n", .{ra});
                return 128;
            }
        }
        return err;
    };
    if (opts.quiet) return if (has_diff) 1 else 0;
    return 0;
}

fn checkIgnoreCommand(repo: Repo, invocation: cli.Invocation, output: *std.Io.Writer) !u8 {
    var quiet = false;
    var nul_terminated = false;
    for (invocation.args) |arg| {
        if (std.mem.eql(u8, arg, "-q") or std.mem.eql(u8, arg, "--quiet")) {
            quiet = true;
        } else if (std.mem.eql(u8, arg, "-z")) {
            nul_terminated = true;
        }
    }
    const stdin = std.Io.File.stdin();
    const bytes = try readBoundedFile(repo.allocator, repo.io, stdin, 16 * 1024 * 1024);
    defer repo.allocator.free(bytes);

    var matcher = try ignore.Matcher.initWithExcludes(repo, invocation.excludes_file);
    defer matcher.deinit();
    matcher.ignore_case = invocation.ignore_case orelse false;

    const delim: u8 = if (nul_terminated) 0 else '\n';
    var parts = std.mem.splitScalar(u8, bytes, delim);
    var matched_any = false;
    var count: usize = 0;
    while (parts.next()) |raw| {
        const trimmed = if (nul_terminated) raw else std.mem.trimEnd(u8, raw, "\r");
        if (trimmed.len == 0) continue;
        count += 1;
        if (count > worktree.max_entries) return error.TooManyFiles;
        var is_dir = trimmed[trimmed.len - 1] == '/';
        var normalized = std.mem.trimEnd(u8, trimmed, "/");
        while (std.mem.startsWith(u8, normalized, "./")) {
            normalized = normalized[2..];
        }
        if (normalized.len == 0) continue;
        if (!is_dir and worktree.validPath(normalized)) {
            if (worktree.parent(repo, normalized, false)) |p| {
                defer p.dir.close(repo.io);
                if (p.dir.statFile(repo.io, p.name, .{ .follow_symlinks = false })) |st| {
                    is_dir = st.kind == .directory;
                } else |_| {}
            } else |_| {}
        }
        if (try isIgnoredWithAncestors(&matcher, normalized, is_dir)) {
            matched_any = true;
            if (!quiet) {
                try output.writeAll(trimmed);
                try output.writeByte(delim);
            }
        }
    }
    return if (matched_any) 0 else 1;
}

const AttrEntry = struct {
    name: []const u8,
    value: []const u8,
};

fn applyAttrFile(
    allocator: std.mem.Allocator,
    data: []const u8,
    rel_path: []const u8,
    attrs: *std.ArrayList(AttrEntry),
) !void {
    const basename = if (std.mem.findScalarLast(u8, rel_path, '/')) |slash| rel_path[slash + 1 ..] else rel_path;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (std.mem.startsWith(u8, line, "[attr]")) continue;
        const sep_idx = std.mem.findAny(u8, line, " \t") orelse continue;
        const raw_pat = line[0..sep_idx];
        const pat = if (raw_pat.len > 0 and raw_pat[0] == '/') raw_pat[1..] else raw_pat;
        const candidate = if (std.mem.findScalar(u8, raw_pat, '/') != null) rel_path else basename;
        if (!(try ignore.matches(pat, candidate))) continue;

        var tokens = std.mem.tokenizeAny(u8, line[sep_idx + 1 ..], " \t");
        while (tokens.next()) |tok| {
            var name: []const u8 = tok;
            var val: []const u8 = "set";
            if (tok[0] == '-' and tok.len > 1) {
                name = tok[1..];
                val = "unset";
            } else if (tok[0] == '!' and tok.len > 1) {
                name = tok[1..];
                val = "unspecified";
            } else if (std.mem.findScalar(u8, tok, '=')) |eq_pos| {
                name = tok[0..eq_pos];
                val = tok[eq_pos + 1 ..];
            }
            if (name.len == 0) continue;
            var updated = false;
            for (attrs.items) |*item| {
                if (std.mem.eql(u8, item.name, name)) {
                    item.value = val;
                    updated = true;
                    break;
                }
            }
            if (!updated) {
                if (attrs.items.len >= 256) return error.TooManyEntries;
                try attrs.append(allocator, .{ .name = name, .value = val });
            }
        }
    }
}

fn checkAttrCommand(repo: Repo, invocation: cli.Invocation, output: *std.Io.Writer) !void {
    var nul_terminated = false;
    for (invocation.args) |arg| {
        if (std.mem.eql(u8, arg, "-z")) nul_terminated = true;
    }
    const stdin = std.Io.File.stdin();
    const bytes = try readBoundedFile(repo.allocator, repo.io, stdin, 16 * 1024 * 1024);
    defer repo.allocator.free(bytes);

    const info_attrs: ?[]u8 = repo.read("info/attributes") catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    defer if (info_attrs) |b| repo.allocator.free(b);

    var attr_cache: std.StringHashMapUnmanaged(?[]u8) = .empty;
    defer {
        var it = attr_cache.iterator();
        while (it.next()) |entry| {
            repo.allocator.free(entry.key_ptr.*);
            if (entry.value_ptr.*) |buf| repo.allocator.free(buf);
        }
        attr_cache.deinit(repo.allocator);
    }

    const delim: u8 = if (nul_terminated) 0 else '\n';
    var parts = std.mem.splitScalar(u8, bytes, delim);
    var count: usize = 0;
    var path_buf: [4096]u8 = @splat(0);
    while (parts.next()) |raw| {
        const path = if (nul_terminated) raw else std.mem.trimEnd(u8, raw, "\r");
        if (path.len == 0) continue;
        count += 1;
        if (count > worktree.max_entries) return error.TooManyFiles;

        var attrs: std.ArrayList(AttrEntry) = .empty;
        defer attrs.deinit(repo.allocator);

        var base: usize = 0;
        for (0..64) |_| {
            const prefix = path[0..base];
            const cached = attr_cache.get(prefix) orelse blk: {
                const attr_path = std.mem.print(&path_buf, "{s}.gitattributes", .{prefix}) catch break :blk null;
                const loaded: ?[]u8 = load_blk: {
                    const p = worktree.parent(repo, attr_path, false) catch break :load_blk null;
                    defer p.dir.close(repo.io);
                    break :load_blk p.dir.readFileAlloc(repo.io, p.name, repo.allocator, .limited(1024 * 1024)) catch null;
                };
                errdefer if (loaded) |buf| repo.allocator.free(buf);
                const key = try repo.allocator.dupe(u8, prefix);
                errdefer repo.allocator.free(key);
                try attr_cache.put(repo.allocator, key, loaded);
                break :blk loaded;
            };
            if (cached) |data| {
                try applyAttrFile(repo.allocator, data, path[base..], &attrs);
            }
            const slash = std.mem.findScalarPos(u8, path, base, '/') orelse break;
            base = slash + 1;
        }
        if (info_attrs) |data| {
            try applyAttrFile(repo.allocator, data, path, &attrs);
        }

        for (attrs.items) |attr| {
            if (nul_terminated) {
                try output.writeAll(path);
                try output.writeByte(0);
                try output.writeAll(attr.name);
                try output.writeByte(0);
                try output.writeAll(attr.value);
                try output.writeByte(0);
            } else {
                try output.print("{s}: {s}: {s}\n", .{ path, attr.name, attr.value });
            }
        }
    }
}

fn readBoundedFile(allocator: std.mem.Allocator, io: std.Io, file: std.Io.File, max_bytes: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var buf: [8192]u8 = undefined;
    var zero_reads: usize = 0;
    const max_reads = try std.math.add(usize, max_bytes, 64);
    for (0..max_reads) |_| {
        const n = file.readStreaming(io, &.{&buf}) catch |err| switch (err) {
            error.EndOfStream => return out.toOwnedSlice(allocator),
            else => return err,
        };
        if (n == 0) {
            zero_reads += 1;
            if (zero_reads >= 16) return error.InputOutput;
            continue;
        }
        zero_reads = 0;
        const next_len = try std.math.add(usize, out.items.len, n);
        if (next_len > max_bytes) return error.FileTooBig;
        try out.appendSlice(allocator, buf[0..n]);
    }
    return error.FileTooBig;
}

const CatFileBatchMode = enum {
    check_type,
    check_name,
    full_batch,
};

fn catFileBatch(repo: Repo, mode: CatFileBatchMode, output: *std.Io.Writer) !void {
    const stdin = std.Io.File.stdin();
    var line_buf: [cli.max_arg_bytes]u8 = @splat(0);
    var line_len: usize = 0;
    var lines_seen: usize = 0;
    var read_buf: [4096]u8 = undefined;
    var zero_reads: usize = 0;
    const max_reads: usize = max_batch_check_lines * 16;
    var cached_index: ?[]worktree.Entry = null;
    defer if (cached_index) |entries| worktree.free(repo, entries);

    for (0..max_reads) |_| {
        const n = stdin.readStreaming(repo.io, &.{&read_buf}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) {
            zero_reads += 1;
            if (zero_reads >= 16) return error.InputOutput;
            continue;
        }
        zero_reads = 0;
        for (read_buf[0..n]) |byte| {
            if (byte == '\n') {
                lines_seen += 1;
                if (lines_seen > max_batch_check_lines) return error.TooManyObjects;
                const raw_line = std.mem.trimEnd(u8, line_buf[0..line_len], "\r");
                try emitBatchLine(repo, mode, raw_line, &cached_index, output);
                line_len = 0;
            } else {
                if (line_len >= line_buf.len) return error.InvalidArguments;
                line_buf[line_len] = byte;
                line_len += 1;
            }
        }
    } else return error.TooManyObjects;
    if (line_len > 0) {
        lines_seen += 1;
        if (lines_seen > max_batch_check_lines) return error.TooManyObjects;
        const raw_line = std.mem.trimEnd(u8, line_buf[0..line_len], "\r");
        try emitBatchLine(repo, mode, raw_line, &cached_index, output);
    }
}

fn emitBatchLine(
    repo: Repo,
    mode: CatFileBatchMode,
    rev: []const u8,
    cached_index: *?[]worktree.Entry,
    output: *std.Io.Writer,
) !void {
    if (rev.len == 0) {
        try output.writeAll(" missing\n");
        return;
    }
    const oid: objects.Oid = if (std.mem.startsWith(u8, rev, ":0:")) blk: {
        var path = rev[3..];
        if (std.mem.startsWith(u8, path, "./")) path = path[2..];
        if (cached_index.* == null) {
            cached_index.* = worktree.index(repo) catch |err| switch (err) {
                error.FileNotFound => &.{},
                else => return err,
            };
        }
        const entries = cached_index.* orelse &.{};
        const idx = std.sort.lowerBound(worktree.Entry, entries, path, comparePathToEntry);
        if (idx < entries.len and std.mem.eql(u8, entries[idx].path, path)) {
            break :blk entries[idx].oid;
        }
        try output.print("{s} missing\n", .{rev});
        return;
    } else if (std.mem.findScalar(u8, rev, ':')) |colon| blk: {
        if (colon == 0 or colon + 1 >= rev.len) {
            try output.print("{s} missing\n", .{rev});
            return;
        }
        var rel_path = rev[colon + 1 ..];
        if (std.mem.startsWith(u8, rel_path, "./")) rel_path = rel_path[2..];
        const tree_oid = resolveTreeOid(repo, rev[0..colon]) catch |err| switch (err) {
            error.UnknownRef, error.InvalidRef, error.UnknownObject, error.InvalidObject, error.NotCommit, error.InvalidTree, error.InvalidTag => {
                try output.print("{s} missing\n", .{rev});
                return;
            },
            else => return err,
        };
        const found = diff.treeBlobAt(repo, tree_oid, rel_path) catch |err| switch (err) {
            error.UnknownObject, error.InvalidObject, error.InvalidTree => {
                try output.print("{s} missing\n", .{rev});
                return;
            },
            else => return err,
        };
        break :blk found orelse {
            try output.print("{s} missing\n", .{rev});
            return;
        };
    } else graph.resolveRev(repo, rev) catch |err| switch (err) {
        error.UnknownRef, error.InvalidRef, error.UnknownObject, error.InvalidObject, error.NotCommit => {
            try output.print("{s} missing\n", .{rev});
            return;
        },
        else => return err,
    };
    switch (mode) {
        .check_name => {
            if (try repo.hasObject(oid)) {
                try output.print("{s}\n", .{objects.formatOid(oid)});
            } else {
                try output.print("{s} missing\n", .{rev});
            }
            return;
        },
        .check_type => {
            const kind = repo.objectType(oid) catch |err| switch (err) {
                error.UnknownObject, error.InvalidObject => {
                    try output.print("{s} missing\n", .{rev});
                    return;
                },
                else => return err,
            };
            try output.print("{s}\n", .{@tagName(kind)});
            return;
        },
        .full_batch => {
            const obj = repo.object(oid) catch |err| switch (err) {
                error.UnknownObject, error.InvalidObject => {
                    try output.print("{s} missing\n", .{rev});
                    return;
                },
                else => return err,
            };
            defer repo.allocator.free(obj.data);
            try output.print("{s} {s} {d}\n", .{ objects.formatOid(oid), @tagName(obj.kind), obj.data.len });
            try output.writeAll(obj.data);
            try output.writeByte('\n');
        },
    }
}

const RevListNode = struct {
    oid: objects.Oid,
    time: i64,
    parent_start: usize,
    parent_count: u8,
    excluded: bool,
    in_heap: bool,
    pushed_excluded: bool,
    expanded_excluded: bool,
};

const RevListHeapItem = struct {
    idx: u32,
    time: i64,
    excluded: bool,
};

fn revListHeapHigher(a: RevListHeapItem, b: RevListHeapItem) bool {
    if (a.time != b.time) return a.time > b.time;
    return a.excluded and !b.excluded;
}

fn revListHeapSiftUp(items: []RevListHeapItem) void {
    var i = items.len - 1;
    while (i > 0) {
        const parent_idx = (i - 1) / 2;
        if (!revListHeapHigher(items[i], items[parent_idx])) break;
        std.mem.swap(RevListHeapItem, &items[parent_idx], &items[i]);
        i = parent_idx;
    }
}

fn revListHeapPop(heap: *std.ArrayList(RevListHeapItem)) ?RevListHeapItem {
    if (heap.items.len == 0) return null;
    const top = heap.items[0];
    const last = heap.pop() orelse return top;
    if (heap.items.len == 0) return top;
    heap.items[0] = last;
    var i: usize = 0;
    while (i * 2 + 1 < heap.items.len) {
        const left = i * 2 + 1;
        const right = left + 1;
        var best = left;
        if (right < heap.items.len and revListHeapHigher(heap.items[right], heap.items[left])) {
            best = right;
        }
        if (!revListHeapHigher(heap.items[best], heap.items[i])) break;
        std.mem.swap(RevListHeapItem, &heap.items[i], &heap.items[best]);
        i = best;
    }
    return top;
}

fn revListNotRemotes(repo: Repo, rev_spec: []const u8, output: *std.Io.Writer) !void {
    const tip_oid = try graph.peel(repo, try graph.resolveRev(repo, rev_spec));
    const all_refs = try repo.refs();
    defer repo.freeRefs(all_refs);

    var nodes: std.ArrayList(RevListNode) = .empty;
    defer nodes.deinit(repo.allocator);
    var edges: std.ArrayList(objects.Oid) = .empty;
    defer edges.deinit(repo.allocator);
    var oid_to_idx: std.AutoHashMapUnmanaged(objects.Oid, u32) = .empty;
    defer oid_to_idx.deinit(repo.allocator);
    var heap: std.ArrayList(RevListHeapItem) = .empty;
    defer heap.deinit(repo.allocator);

    var header: graph.CommitHeader = undefined;
    var included_in_heap: usize = 0;

    // Seed excluded tips from refs/remotes/*
    for (all_refs) |ref| {
        if (!std.mem.startsWith(u8, ref.name, "refs/remotes/")) continue;
        const remote_commit = graph.peel(repo, ref.oid) catch |err| switch (err) {
            error.NotCommit, error.UnknownObject, error.InvalidTag => continue,
            else => return err,
        };
        if (oid_to_idx.contains(remote_commit)) continue;
        if (nodes.items.len >= graph.max_commits) return error.TooManyCommits;
        graph.loadCommitHeader(repo, remote_commit, &header) catch |err| switch (err) {
            error.NotCommit, error.UnknownObject => continue,
            else => return err,
        };
        const new_idx = std.math.cast(u32, nodes.items.len) orelse return error.TooManyCommits;
        const p_start = edges.items.len;
        try edges.appendSlice(repo.allocator, header.parents[0..header.parent_count]);
        const p_count = std.math.cast(u8, header.parent_count) orelse return error.TooManyParents;
        try nodes.ensureUnusedCapacity(repo.allocator, 1);
        try oid_to_idx.ensureUnusedCapacity(repo.allocator, 1);
        try heap.ensureUnusedCapacity(repo.allocator, 1);
        nodes.appendAssumeCapacity(.{
            .oid = remote_commit,
            .time = header.committer_time,
            .parent_start = p_start,
            .parent_count = p_count,
            .excluded = true,
            .in_heap = false,
            .pushed_excluded = true,
            .expanded_excluded = false,
        });
        oid_to_idx.putAssumeCapacity(remote_commit, new_idx);
        heap.appendAssumeCapacity(.{ .idx = new_idx, .time = header.committer_time, .excluded = true });
        revListHeapSiftUp(heap.items);
    }

    // Seed included tip
    if (oid_to_idx.contains(tip_oid)) {
        // Already excluded by a remote ref
        return;
    }
    try graph.loadCommitHeader(repo, tip_oid, &header);
    {
        const tip_idx = std.math.cast(u32, nodes.items.len) orelse return error.TooManyCommits;
        const p_start = edges.items.len;
        try edges.appendSlice(repo.allocator, header.parents[0..header.parent_count]);
        const p_count = std.math.cast(u8, header.parent_count) orelse return error.TooManyParents;
        try nodes.ensureUnusedCapacity(repo.allocator, 1);
        try oid_to_idx.ensureUnusedCapacity(repo.allocator, 1);
        try heap.ensureUnusedCapacity(repo.allocator, 1);
        nodes.appendAssumeCapacity(.{
            .oid = tip_oid,
            .time = header.committer_time,
            .parent_start = p_start,
            .parent_count = p_count,
            .excluded = false,
            .in_heap = true,
            .pushed_excluded = false,
            .expanded_excluded = false,
        });
        oid_to_idx.putAssumeCapacity(tip_oid, tip_idx);
        heap.appendAssumeCapacity(.{ .idx = tip_idx, .time = header.committer_time, .excluded = false });
        revListHeapSiftUp(heap.items);
        included_in_heap += 1;
    }

    const max_steps: usize = graph.max_commits * 4;
    for (0..max_steps) |_| {
        if (included_in_heap == 0) return;
        const top = revListHeapPop(&heap) orelse return;
        const idx: usize = top.idx;
        if (top.excluded) {
            if (nodes.items[idx].expanded_excluded) continue;
            nodes.items[idx].expanded_excluded = true;
            const p_start = nodes.items[idx].parent_start;
            const p_count: usize = nodes.items[idx].parent_count;
            for (0..p_count) |p_i| {
                const parent_oid = edges.items[p_start + p_i];
                if (oid_to_idx.get(parent_oid)) |existing_idx| {
                    const ex: usize = existing_idx;
                    if (!nodes.items[ex].excluded) {
                        nodes.items[ex].excluded = true;
                        if (nodes.items[ex].in_heap) included_in_heap -= 1;
                    }
                    if (!nodes.items[ex].pushed_excluded) {
                        nodes.items[ex].pushed_excluded = true;
                        try heap.append(repo.allocator, .{ .idx = existing_idx, .time = nodes.items[ex].time, .excluded = true });
                        revListHeapSiftUp(heap.items);
                    }
                } else {
                    if (included_in_heap == 0) break;
                    if (nodes.items.len >= graph.max_commits) return error.TooManyCommits;
                    try graph.loadCommitHeader(repo, parent_oid, &header);
                    const new_idx = std.math.cast(u32, nodes.items.len) orelse return error.TooManyCommits;
                    const new_p_start = edges.items.len;
                    try edges.appendSlice(repo.allocator, header.parents[0..header.parent_count]);
                    const new_p_count = std.math.cast(u8, header.parent_count) orelse return error.TooManyParents;
                    try nodes.ensureUnusedCapacity(repo.allocator, 1);
                    try oid_to_idx.ensureUnusedCapacity(repo.allocator, 1);
                    try heap.ensureUnusedCapacity(repo.allocator, 1);
                    nodes.appendAssumeCapacity(.{
                        .oid = parent_oid,
                        .time = header.committer_time,
                        .parent_start = new_p_start,
                        .parent_count = new_p_count,
                        .excluded = true,
                        .in_heap = false,
                        .pushed_excluded = true,
                        .expanded_excluded = false,
                    });
                    oid_to_idx.putAssumeCapacity(parent_oid, new_idx);
                    heap.appendAssumeCapacity(.{ .idx = new_idx, .time = header.committer_time, .excluded = true });
                    revListHeapSiftUp(heap.items);
                }
            }
        } else {
            nodes.items[idx].in_heap = false;
            if (nodes.items[idx].excluded) continue;
            included_in_heap -= 1;
            try output.print("{s}\n", .{objects.formatOid(nodes.items[idx].oid)});
            const p_start = nodes.items[idx].parent_start;
            const p_count: usize = nodes.items[idx].parent_count;
            for (0..p_count) |p_i| {
                const parent_oid = edges.items[p_start + p_i];
                if (oid_to_idx.contains(parent_oid)) continue;
                if (nodes.items.len >= graph.max_commits) return error.TooManyCommits;
                try graph.loadCommitHeader(repo, parent_oid, &header);
                const new_idx = std.math.cast(u32, nodes.items.len) orelse return error.TooManyCommits;
                const new_p_start = edges.items.len;
                try edges.appendSlice(repo.allocator, header.parents[0..header.parent_count]);
                const new_p_count = std.math.cast(u8, header.parent_count) orelse return error.TooManyParents;
                try nodes.ensureUnusedCapacity(repo.allocator, 1);
                try oid_to_idx.ensureUnusedCapacity(repo.allocator, 1);
                try heap.ensureUnusedCapacity(repo.allocator, 1);
                nodes.appendAssumeCapacity(.{
                    .oid = parent_oid,
                    .time = header.committer_time,
                    .parent_start = new_p_start,
                    .parent_count = new_p_count,
                    .excluded = false,
                    .in_heap = true,
                    .pushed_excluded = false,
                    .expanded_excluded = false,
                });
                oid_to_idx.putAssumeCapacity(parent_oid, new_idx);
                heap.appendAssumeCapacity(.{ .idx = new_idx, .time = header.committer_time, .excluded = false });
                revListHeapSiftUp(heap.items);
                included_in_heap += 1;
            }
        }
    }
    return error.TooManyCommits;
}

fn readTreeCommand(repo: Repo, args: []const []const u8) !void {
    if (args.len == 1 and std.mem.eql(u8, args[0], "--empty")) {
        try stage.writeIndexLocked(repo, &.{});
        return;
    }
    var update_worktree = false;
    var reset_worktree = false;
    var tree_rev: []const u8 = "";
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "-u")) {
            update_worktree = true;
        } else if (std.mem.eql(u8, arg, "--reset")) {
            reset_worktree = true;
        } else {
            tree_rev = arg;
        }
    }
    try stage.readTree(repo, tree_rev, update_worktree, reset_worktree);
}

fn addCommand(repo: Repo, args: []const []const u8) !void {
    var all = false;
    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(repo.allocator);
    var after_dash = false;
    for (args) |arg| {
        if (!after_dash and std.mem.eql(u8, arg, "--")) {
            after_dash = true;
            continue;
        }
        if (!after_dash and std.mem.eql(u8, arg, "-A")) {
            all = true;
            continue;
        }
        if (paths.items.len >= cli.max_args) return error.InvalidArguments;
        try paths.append(repo.allocator, arg);
    }
    try stage.add(repo, all, paths.items);
}

fn commitCommand(repo: Repo, args: []const []const u8) !void {
    var amend = false;
    var quiet = false;
    var file_path: ?[]const u8 = null;
    var msg_buf: std.ArrayList(u8) = .empty;
    defer msg_buf.deinit(repo.allocator);
    var msg_count: usize = 0;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--no-verify")) continue;
        if (std.mem.eql(u8, arg, "--quiet") or std.mem.eql(u8, arg, "-q")) {
            quiet = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--amend")) {
            amend = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "-m")) {
            i += 1;
            const part = args[i];
            if (msg_count > 0) {
                const next_sep = try std.math.add(usize, msg_buf.items.len, 2);
                if (next_sep > max_commit_message_bytes) return error.FileTooBig;
                try msg_buf.appendSlice(repo.allocator, "\n\n");
            }
            const next_len = try std.math.add(usize, msg_buf.items.len, part.len);
            if (next_len > max_commit_message_bytes) return error.FileTooBig;
            try msg_buf.appendSlice(repo.allocator, part);
            msg_count += 1;
            continue;
        }
        if (std.mem.eql(u8, arg, "-F")) {
            i += 1;
            file_path = args[i];
            continue;
        }
    }

    var owned_msg: ?[]u8 = null;
    defer if (owned_msg) |bytes| repo.allocator.free(bytes);

    const message: []const u8 = if (file_path) |path| blk: {
        if (std.mem.eql(u8, path, "-")) {
            const msg = try readBoundedFile(repo.allocator, repo.io, std.Io.File.stdin(), max_commit_message_bytes);
            owned_msg = msg;
            break :blk msg;
        }
        // misra-lint: allow deprecated_api std.fs.path.isAbsolute is current; this is not deprecated std.Io.Dir.path.
        const base_dir = if (std.fs.path.isAbsolute(path)) std.Io.Dir.cwd() else repo.dir;
        const file = try base_dir.openFile(repo.io, path, .{});
        defer file.close(repo.io);
        const msg = try readBoundedFile(repo.allocator, repo.io, file, max_commit_message_bytes);
        owned_msg = msg;
        break :blk msg;
    } else if (msg_count > 0)
        msg_buf.items
    else if (amend) blk: {
        const head_oid = try repo.resolve("HEAD");
        const head_obj = try repo.object(head_oid);
        defer repo.allocator.free(head_obj.data);
        if (head_obj.kind != .commit) return error.InvalidCommit;
        const parsed = try graph.parseCommit(head_obj.data);
        const msg = try repo.allocator.dupe(u8, parsed.message);
        owned_msg = msg;
        break :blk msg;
    } else return error.InvalidArguments;

    _ = try stage.commit(repo, .{
        .message = message,
        .amend = amend,
        .quiet = quiet,
    });
}

fn restoreCommand(repo: Repo, args: []const []const u8) !void {
    var staged = false;
    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(repo.allocator);
    var after_dash = false;
    for (args) |arg| {
        if (!after_dash and std.mem.eql(u8, arg, "--")) {
            after_dash = true;
            continue;
        }
        if (!after_dash and std.mem.eql(u8, arg, "--staged")) {
            staged = true;
            continue;
        }
        if (paths.items.len >= cli.max_args) return error.InvalidArguments;
        try paths.append(repo.allocator, arg);
    }
    try stage.restore(repo, staged, paths.items);
}

fn worktreeCommand(repo: Repo, args: []const []const u8, output: *std.Io.Writer) !void {
    if (std.mem.eql(u8, args[0], "list")) {
        var nul_terminated = false;
        for (args[1..]) |arg| {
            if (std.mem.eql(u8, arg, "-z")) nul_terminated = true;
        }
        try worktrees.listPorcelainWithSep(repo, if (nul_terminated) 0 else '\n', output);
        return;
    }
    if (std.mem.eql(u8, args[0], "add")) {
        var opts: worktrees.AddOptions = .{};
        var pos: [2][]const u8 = @splat("");
        var pos_count: usize = 0;
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (std.mem.eql(u8, arg, "--quiet") or std.mem.eql(u8, arg, "-q")) {
                opts.quiet = true;
            } else if (std.mem.eql(u8, arg, "--no-track") or std.mem.eql(u8, arg, "--track")) {
                continue;
            } else if (std.mem.eql(u8, arg, "--detach")) {
                opts.detach = true;
            } else if (std.mem.eql(u8, arg, "-b")) {
                i += 1;
                opts.new_branch = args[i];
            } else {
                if (pos_count >= 2) return error.InvalidArguments;
                pos[pos_count] = arg;
                pos_count += 1;
            }
        }
        const rev: ?[]const u8 = if (pos_count == 2) pos[1] else null;
        try worktrees.add(repo, pos[0], rev, opts);
        return;
    }
    if (std.mem.eql(u8, args[0], "unlock")) {
        try worktrees.unlock(repo, args[1]);
        return;
    }
    if (std.mem.eql(u8, args[0], "remove")) {
        var force = false;
        var path: []const u8 = "";
        for (args[1..]) |arg| {
            if (std.mem.eql(u8, arg, "--force") or std.mem.eql(u8, arg, "-f")) {
                force = true;
            } else {
                path = arg;
            }
        }
        try worktrees.remove(repo, path, force);
        return;
    }
    if (std.mem.eql(u8, args[0], "prune")) {
        try worktrees.prune(repo);
        return;
    }
    return error.InvalidArguments;
}

fn mergeCommand(repo: Repo, args: []const []const u8) !u8 {
    if (args.len == 1 and std.mem.eql(u8, args[0], "--abort")) {
        try merge.abortMerge(repo);
        return 0;
    }
    var mode: merge.MergeMode = .normal;
    var message: ?[]const u8 = null;
    var target: []const u8 = "";
    var after_dash = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (!after_dash and std.mem.eql(u8, arg, "--")) {
            after_dash = true;
            continue;
        }
        if (after_dash) {
            target = arg;
            continue;
        }
        if (std.mem.eql(u8, arg, "--ff-only")) {
            mode = .ff_only;
        } else if (std.mem.eql(u8, arg, "--no-ff")) {
            mode = .no_ff;
        } else if (std.mem.eql(u8, arg, "--squash")) {
            mode = .squash;
        } else if (std.mem.eql(u8, arg, "--no-verify")) {
            continue;
        } else if (std.mem.eql(u8, arg, "-m")) {
            i += 1;
            message = args[i];
        } else {
            target = arg;
        }
    }
    const outcome = try merge.merge(repo, target, mode, message);
    return if (outcome == .conflicted) 1 else 0;
}

fn lsRemoteCommand(repo: Repo, invocation: cli.Invocation, output: *std.Io.Writer) !void {
    const args = invocation.args;
    var heads_only = false;
    var tags_only = false;
    var show_symref = false;
    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(repo.allocator);
    var after_dash = false;
    for (args) |arg| {
        if (!after_dash and std.mem.eql(u8, arg, "--")) {
            after_dash = true;
            continue;
        }
        if (!after_dash and std.mem.eql(u8, arg, "--heads")) {
            heads_only = true;
            continue;
        }
        if (!after_dash and std.mem.eql(u8, arg, "--tags")) {
            tags_only = true;
            continue;
        }
        if (!after_dash and std.mem.eql(u8, arg, "--symref")) {
            show_symref = true;
            continue;
        }
        if (pos.items.len >= cli.max_args) return error.InvalidArguments;
        try pos.append(repo.allocator, arg);
    }
    if (pos.items.len == 0) return error.InvalidArguments;
    const patterns: []const []const u8 = if (pos.items.len > 1) pos.items[1..] else &.{};
    const target = pos.items[0];
    const resolved_url: ?[]u8 = blk: {
        const cfg = repo.read("config") catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        defer if (cfg) |c| repo.allocator.free(c);
        if (cfg) |c| {
            const section = try repo.allocator.print("remote \"{s}\"", .{target});
            defer repo.allocator.free(section);
            if (config_file.value(c, section, "url")) |raw_url| {
                break :blk try rewriteUrlInsteadOf(repo.allocator, invocation, raw_url);
            }
        }
        break :blk try rewriteUrlInsteadOf(repo.allocator, invocation, target);
    };
    defer if (resolved_url) |u| repo.allocator.free(u);
    try transport.lsRemoteWithSymref(repo, resolved_url orelse target, heads_only, tags_only, show_symref, patterns, output);
}

fn pushCommand(repo: Repo, invocation: cli.Invocation) !void {
    const args = invocation.args;
    var opts: transport.PushOptions = .{};
    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(repo.allocator);
    var after_dash = false;
    for (args) |arg| {
        if (!after_dash and std.mem.eql(u8, arg, "--")) {
            after_dash = true;
            continue;
        }
        if (!after_dash and (std.mem.eql(u8, arg, "--set-upstream") or std.mem.eql(u8, arg, "-u"))) {
            opts.set_upstream = true;
            continue;
        }
        if (!after_dash and std.mem.eql(u8, arg, "--dry-run")) {
            opts.dry_run = true;
            continue;
        }
        if (pos.items.len >= cli.max_args) return error.InvalidArguments;
        try pos.append(repo.allocator, arg);
    }
    const remote_arg: ?[]const u8 = if (pos.items.len >= 1) pos.items[0] else null;
    const refspecs: []const []const u8 = if (pos.items.len >= 2) pos.items[1..] else &.{};
    var rewritten_url: ?[]u8 = null;
    defer if (rewritten_url) |u| repo.allocator.free(u);
    if (remote_arg) |arg| {
        const cfg = repo.read("config") catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        defer if (cfg) |c| repo.allocator.free(c);
        var found_remote = false;
        if (cfg) |c| {
            const section = try repo.allocator.print("remote \"{s}\"", .{arg});
            defer repo.allocator.free(section);
            if (config_file.value(c, section, "pushurl") orelse config_file.value(c, section, "url")) |raw_url| {
                rewritten_url = try rewriteUrlInsteadOf(repo.allocator, invocation, raw_url);
                found_remote = true;
            }
        }
        if (!found_remote) {
            const candidate = try rewriteUrlInsteadOf(repo.allocator, invocation, arg);
            if (std.mem.startsWith(u8, candidate, "http://") or std.mem.startsWith(u8, candidate, "https://")) {
                rewritten_url = candidate;
            } else {
                repo.allocator.free(candidate);
            }
        }
    } else {
        const cfg = repo.read("config") catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        defer if (cfg) |c| repo.allocator.free(c);
        if (cfg) |c| {
            const head_ref = try repo.head();
            defer if (head_ref) |h| repo.allocator.free(h);
            var remote_name: []const u8 = "origin";
            if (head_ref) |h| {
                if (std.mem.startsWith(u8, h, "refs/heads/")) {
                    const br_sec = try repo.allocator.print("branch \"{s}\"", .{h[11..]});
                    defer repo.allocator.free(br_sec);
                    remote_name = config_file.value(c, br_sec, "remote") orelse "origin";
                }
            }
            const section = try repo.allocator.print("remote \"{s}\"", .{remote_name});
            defer repo.allocator.free(section);
            if (config_file.value(c, section, "pushurl") orelse config_file.value(c, section, "url")) |raw_url| {
                rewritten_url = try rewriteUrlInsteadOf(repo.allocator, invocation, raw_url);
            }
        }
    }
    opts.url_override = rewritten_url;
    try transport.push(repo, remote_arg, refspecs, opts);
}

fn pathMatchesPrefix(path: []const u8, target: []const u8, recursive: bool) bool {
    const clean = std.mem.trimEnd(u8, target, "/");
    if (clean.len == 0 or std.mem.eql(u8, clean, ".")) return true;
    if (std.mem.eql(u8, path, clean)) return true;
    if (!recursive) return false;
    return path.len > clean.len and std.mem.startsWith(u8, path, clean) and path[clean.len] == '/';
}

fn pathMatchesAny(path: []const u8, targets: []const []const u8, recursive: bool) bool {
    for (targets) |t| {
        if (pathMatchesPrefix(path, t, recursive)) return true;
    }
    return false;
}

fn resetCommand(repo: Repo, args: []const []const u8) !void {
    var dash_idx: ?usize = null;
    for (args, 0..) |arg, i| {
        if (std.mem.eql(u8, arg, "--")) {
            dash_idx = i;
            break;
        }
    }
    if (dash_idx) |di| {
        const paths = args[di + 1 ..];
        if (paths.len > 0) {
            var rev: []const u8 = "HEAD";
            for (args[0..di]) |arg| {
                if (arg.len > 0 and arg[0] != '-') rev = arg;
            }
            const rev_oid = try graph.resolveRev(repo, rev);
            const target_tree = try worktree.tree(repo, rev_oid);
            defer worktree.free(repo, target_tree);
            const cur_index = worktree.index(repo) catch |err| switch (err) {
                error.FileNotFound => try repo.allocator.alloc(worktree.Entry, 0),
                else => return err,
            };
            defer worktree.free(repo, cur_index);
            _ = try sparse.carryOver(repo, target_tree, cur_index);

            var next: std.ArrayList(worktree.Entry) = .empty;
            defer {
                for (next.items) |e| repo.allocator.free(e.path);
                next.deinit(repo.allocator);
            }
            for (cur_index) |e| {
                if (pathMatchesAny(e.path, paths, true)) continue;
                const copy_path = try repo.allocator.dupe(u8, e.path);
                errdefer repo.allocator.free(copy_path);
                var copy = e;
                copy.path = copy_path;
                try next.append(repo.allocator, copy);
            }
            for (target_tree) |te| {
                if (!pathMatchesAny(te.path, paths, true)) continue;
                const copy_path = try repo.allocator.dupe(u8, te.path);
                errdefer repo.allocator.free(copy_path);
                var copy = te;
                copy.path = copy_path;
                try next.append(repo.allocator, copy);
            }
            std.mem.sort(worktree.Entry, next.items, {}, struct {
                fn less(_: void, a: worktree.Entry, b: worktree.Entry) bool {
                    const ord = std.mem.order(u8, a.path, b.path);
                    if (ord != .eq) return ord == .lt;
                    return a.stage < b.stage;
                }
            }.less);
            try stage.writeIndexLocked(repo, next.items);
            return;
        }
    }
    try mutate.reset(repo, try graph.resolveRev(repo, args[1]), true, true);
}

fn cleanSubtreeSafe(
    repo: Repo,
    entries: []const worktree.Entry,
    matcher: *ignore.Matcher,
    root_path: []const u8,
) !void {
    const p = worktree.parent(repo, root_path, false) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return,
        else => return err,
    };
    defer p.dir.close(repo.io);
    const sub_dir = p.dir.openDir(repo.io, p.name, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return,
        else => return err,
    };
    {
        defer sub_dir.close(repo.io);
        if (sub_dir.statFile(repo.io, ".git", .{ .follow_symlinks = false })) |_| {
            return;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }

        var walker = try sub_dir.walk(repo.allocator);
        defer Repo.finishWalk(&walker, repo.io);
        var dirs: std.ArrayList([]u8) = .empty;
        defer {
            for (dirs.items) |d| repo.allocator.free(d);
            dirs.deinit(repo.allocator);
        }
        var visits: usize = 0;
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        while (try walker.next(repo.io)) |entry| {
            visits += 1;
            if (visits > worktree.max_entries) return error.TooManyFiles;
            const full_path = std.mem.print(&path_buf, "{s}/{s}", .{ root_path, entry.path }) catch return error.UnsafeTreePath;
            if (std.ascii.eqlIgnoreCase(entry.basename, ".git")) {
                if (entry.kind == .directory) walker.leave(repo.io);
                continue;
            }
            if (entry.kind == .directory) {
                const is_nested = blk: {
                    const child_dir = entry.dir.openDir(repo.io, entry.basename, .{ .follow_symlinks = false }) catch |err| switch (err) {
                        error.FileNotFound, error.NotDir => break :blk false,
                        else => return err,
                    };
                    defer child_dir.close(repo.io);
                    if (child_dir.statFile(repo.io, ".git", .{ .follow_symlinks = false })) |_| {
                        break :blk true;
                    } else |err| switch (err) {
                        error.FileNotFound => break :blk false,
                        else => return err,
                    }
                };
                if (is_nested) {
                    walker.leave(repo.io);
                    continue;
                }
                if (try isIgnoredWithAncestors(matcher, full_path, true)) {
                    walker.leave(repo.io);
                    continue;
                }
                const copy = try repo.allocator.dupe(u8, full_path);
                errdefer repo.allocator.free(copy);
                try dirs.append(repo.allocator, copy);
                continue;
            }
            if (isTracked(entries, full_path)) continue;
            if (try isIgnoredWithAncestors(matcher, full_path, false)) continue;
            entry.dir.deleteFile(repo.io, entry.basename) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            };
        }
        var rem = dirs.items.len;
        while (rem > 0) {
            rem -= 1;
            const dp = worktree.parent(repo, dirs.items[rem], false) catch |err| switch (err) {
                error.FileNotFound, error.NotDir => continue,
                else => return err,
            };
            defer dp.dir.close(repo.io);
            dp.dir.deleteDir(repo.io, dp.name) catch |err| switch (err) {
                error.DirNotEmpty, error.FileNotFound => {},
                else => return err,
            };
        }
    }
    p.dir.deleteDir(repo.io, p.name) catch |err| switch (err) {
        error.DirNotEmpty, error.FileNotFound => {},
        else => return err,
    };
}

fn cleanCommand(repo: Repo, args: []const []const u8) !void {
    var dash_idx: ?usize = null;
    for (args, 0..) |arg, i| {
        if (std.mem.eql(u8, arg, "--")) {
            dash_idx = i;
            break;
        }
    }
    if (dash_idx) |di| {
        const paths = args[di + 1 ..];
        if (paths.len > 0) {
            const idx = worktree.indexBorrowed(repo) catch |err| switch (err) {
                error.FileNotFound => worktree.BorrowedIndex{ .backing = &.{}, .entries = &.{}, .mtime_ns = 0, .root_tree_oid = null },
                else => return err,
            };
            defer idx.deinit(repo.allocator);
            ensureSorted(idx.entries);

            var matcher = try ignore.Matcher.init(repo);
            defer matcher.deinit();

            for (paths) |raw_path| {
                const clean_path = std.mem.trimEnd(u8, raw_path, "/");
                if (clean_path.len == 0 or !worktree.validPath(clean_path)) continue;
                if (isTracked(idx.entries, clean_path)) continue;
                const p = worktree.parent(repo, clean_path, false) catch |err| switch (err) {
                    error.FileNotFound, error.NotDir => continue,
                    else => return err,
                };
                defer p.dir.close(repo.io);
                const st = p.dir.statFile(repo.io, p.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
                    error.FileNotFound => continue,
                    else => return err,
                };
                const is_dir = st.kind == .directory;
                if (try isIgnoredWithAncestors(&matcher, clean_path, is_dir)) continue;
                if (is_dir) {
                    try cleanSubtreeSafe(repo, idx.entries, &matcher, clean_path);
                } else {
                    try p.dir.deleteFile(repo.io, p.name);
                }
            }
            return;
        }
    }
    try mutate.clean(repo);
}

fn rmCommand(repo: Repo, args: []const []const u8) !void {
    var cached = false;
    var recursive = false;
    var ignore_unmatch = false;
    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(repo.allocator);
    var after_dash = false;
    for (args) |arg| {
        if (!after_dash and std.mem.eql(u8, arg, "--")) {
            after_dash = true;
            continue;
        }
        if (!after_dash and arg[0] == '-') {
            if (std.mem.eql(u8, arg, "--cached")) {
                cached = true;
            } else if (std.mem.eql(u8, arg, "-r")) {
                recursive = true;
            } else if (std.mem.eql(u8, arg, "--ignore-unmatch")) {
                ignore_unmatch = true;
            }
            continue;
        }
        if (paths.items.len >= cli.max_args) return error.InvalidArguments;
        try paths.append(repo.allocator, arg);
    }
    const target_paths = paths.items;
    const cur_index = worktree.index(repo) catch |err| switch (err) {
        error.FileNotFound => if (ignore_unmatch) return else return error.FileNotFound,
        else => return err,
    };
    defer worktree.free(repo, cur_index);

    var kept: std.ArrayList(worktree.Entry) = .empty;
    defer kept.deinit(repo.allocator);
    var removed: usize = 0;
    for (cur_index) |entry| {
        if (pathMatchesAny(entry.path, target_paths, recursive)) {
            removed += 1;
            if (!cached) {
                if (worktree.parent(repo, entry.path, false)) |p| {
                    defer p.dir.close(repo.io);
                    p.dir.deleteFile(repo.io, p.name) catch |err| switch (err) {
                        error.FileNotFound => {},
                        else => return err,
                    };
                } else |err| switch (err) {
                    error.FileNotFound, error.NotDir => {},
                    else => return err,
                }
            }
            continue;
        }
        try kept.append(repo.allocator, entry);
    }
    if (removed == 0 and !ignore_unmatch) return error.FileNotFound;
    if (removed > 0) {
        try stage.writeIndexLocked(repo, kept.items);
    }
}

fn mvCommand(repo: Repo, args: []const []const u8) !void {
    var pos: [2][]const u8 = @splat("");
    var pos_count: usize = 0;
    var after_dash = false;
    for (args) |arg| {
        if (!after_dash and std.mem.eql(u8, arg, "--")) {
            after_dash = true;
            continue;
        }
        if (!after_dash and arg[0] == '-') continue;
        if (pos_count >= 2) return error.InvalidArguments;
        pos[pos_count] = arg;
        pos_count += 1;
    }
    if (pos_count != 2) return error.InvalidArguments;
    const src = std.mem.trimEnd(u8, pos[0], "/");
    const dst = std.mem.trimEnd(u8, pos[1], "/");
    if (!worktree.validPath(src) or !worktree.validPath(dst)) return error.UnsafeTreePath;

    const src_p = try worktree.parent(repo, src, false);
    defer src_p.dir.close(repo.io);
    const dst_p = try worktree.parent(repo, dst, true);
    defer dst_p.dir.close(repo.io);
    std.Io.Dir.rename(src_p.dir, src_p.name, dst_p.dir, dst_p.name, repo.io) catch |err| switch (err) {
        error.CrossDevice => {
            try worktree.copyFileReflink(repo.io, src_p.dir, src_p.name, dst_p.dir, dst_p.name, null);
            try src_p.dir.deleteFile(repo.io, src_p.name);
        },
        else => return err,
    };

    const cur_index = try worktree.index(repo);
    defer worktree.free(repo, cur_index);
    var next: std.ArrayList(worktree.Entry) = .empty;
    defer {
        for (next.items) |e| repo.allocator.free(e.path);
        next.deinit(repo.allocator);
    }
    for (cur_index) |entry| {
        const new_path: []u8 = if (std.mem.eql(u8, entry.path, src))
            try repo.allocator.dupe(u8, dst)
        else if (entry.path.len > src.len and std.mem.startsWith(u8, entry.path, src) and entry.path[src.len] == '/')
            try repo.allocator.print("{s}{s}", .{ dst, entry.path[src.len..] })
        else
            try repo.allocator.dupe(u8, entry.path);
        errdefer repo.allocator.free(new_path);
        var copy = entry;
        copy.path = new_path;
        try next.append(repo.allocator, copy);
    }
    std.mem.sort(worktree.Entry, next.items, {}, struct {
        fn less(_: void, a: worktree.Entry, b: worktree.Entry) bool {
            const ord = std.mem.order(u8, a.path, b.path);
            if (ord != .eq) return ord == .lt;
            return a.stage < b.stage;
        }
    }.less);
    try stage.writeIndexLocked(repo, next.items);
}

fn updateIndexCommand(repo: Repo, args: []const []const u8) !void {
    var nul_terminated = false;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "-z")) nul_terminated = true;
    }
    const stdin = std.Io.File.stdin();
    const bytes = try readBoundedFile(repo.allocator, repo.io, stdin, 32 * 1024 * 1024);
    defer repo.allocator.free(bytes);

    const existing = worktree.index(repo) catch |err| switch (err) {
        error.FileNotFound => try repo.allocator.alloc(worktree.Entry, 0),
        else => return err,
    };
    defer worktree.free(repo, existing);

    var entries: std.ArrayList(worktree.Entry) = .empty;
    defer {
        for (entries.items) |e| repo.allocator.free(e.path);
        entries.deinit(repo.allocator);
    }
    for (existing) |e| {
        const copy_path = try repo.allocator.dupe(u8, e.path);
        errdefer repo.allocator.free(copy_path);
        var copy = e;
        copy.path = copy_path;
        try entries.append(repo.allocator, copy);
    }

    const delim: u8 = if (nul_terminated) 0 else '\n';
    var parts = std.mem.splitScalar(u8, bytes, delim);
    var count: usize = 0;
    while (parts.next()) |raw| {
        const rec = if (nul_terminated) raw else std.mem.trimEnd(u8, raw, "\r");
        if (rec.len == 0) continue;
        count += 1;
        if (count > worktree.max_entries) return error.TooManyFiles;

        const tab = std.mem.findScalar(u8, rec, '\t') orelse return error.InvalidArguments;
        const meta = rec[0..tab];
        const path = rec[tab + 1 ..];
        if (!worktree.validPath(path)) return error.UnsafeTreePath;

        var toks = std.mem.tokenizeScalar(u8, meta, ' ');
        const mode_str = toks.next() orelse return error.InvalidArguments;
        const mode = std.fmt.parseInt(u32, mode_str, 8) catch return error.InvalidArguments;
        const second = toks.next() orelse return error.InvalidArguments;
        const oid_str = if (std.mem.eql(u8, second, "blob") or std.mem.eql(u8, second, "tree") or std.mem.eql(u8, second, "commit"))
            (toks.next() orelse return error.InvalidArguments)
        else
            second;
        const stage_num: u2 = if (toks.next()) |st_str|
            (std.fmt.parseInt(u2, st_str, 10) catch return error.InvalidArguments)
        else
            0;

        var wi: usize = 0;
        while (wi < entries.items.len) {
            if (std.mem.eql(u8, entries.items[wi].path, path) and (mode == 0 or entries.items[wi].stage == stage_num)) {
                repo.allocator.free(entries.items[wi].path);
                _ = entries.swapRemove(wi);
            } else {
                wi += 1;
            }
        }
        if (mode == 0) continue;
        const oid = try objects.parseOid(oid_str);
        if (entries.items.len >= worktree.max_entries) return error.TooManyFiles;
        const owned_path = try repo.allocator.dupe(u8, path);
        errdefer repo.allocator.free(owned_path);
        try entries.append(repo.allocator, .{
            .path = owned_path,
            .oid = oid,
            .mode = mode,
            .stage = stage_num,
        });
    }

    std.mem.sort(worktree.Entry, entries.items, {}, struct {
        fn less(_: void, a: worktree.Entry, b: worktree.Entry) bool {
            const ord = std.mem.order(u8, a.path, b.path);
            if (ord != .eq) return ord == .lt;
            return a.stage < b.stage;
        }
    }.less);
    try stage.writeIndexLocked(repo, entries.items);
}

fn stashListCommand(repo: Repo, args: []const []const u8, output: *std.Io.Writer) !void {
    var format_spec: ?[]const u8 = null;
    for (args) |arg| {
        if (std.mem.startsWith(u8, arg, "--format=")) {
            format_spec = arg["--format=".len..];
        }
    }
    const log_bytes = repo.read("logs/refs/stash") catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer repo.allocator.free(log_bytes);

    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(repo.allocator);
    var it = std.mem.splitScalar(u8, log_bytes, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) continue;
        try lines.append(repo.allocator, line);
    }

    var idx_from_top: usize = 0;
    var rev_i: usize = lines.items.len;
    while (rev_i > 0) : (idx_from_top += 1) {
        rev_i -= 1;
        const line = lines.items[rev_i];
        const msg = if (std.mem.findScalar(u8, line, '\t')) |tab| line[tab + 1 ..] else "";
        var gd_buf: [64]u8 = @splat(0);
        const gd = std.mem.print(&gd_buf, "stash@{{{d}}}", .{idx_from_top}) catch return error.Overflow;
        if (format_spec) |spec| {
            var i: usize = 0;
            while (i < spec.len) {
                if (spec[i] != '%') {
                    try output.writeByte(spec[i]);
                    i += 1;
                    continue;
                }
                if (i + 2 < spec.len and spec[i + 1] == 'g' and spec[i + 2] == 'd') {
                    try output.writeAll(gd);
                    i += 3;
                } else if (i + 1 < spec.len and spec[i + 1] == 's') {
                    try output.writeAll(msg);
                    i += 2;
                } else if (i + 3 < spec.len and spec[i + 1] == 'x') {
                    const byte = std.fmt.parseInt(u8, spec[i + 2 .. i + 4], 16) catch return error.UnsupportedFormat;
                    try output.writeByte(byte);
                    i += 4;
                } else if (i + 1 < spec.len and spec[i + 1] == '%') {
                    try output.writeByte('%');
                    i += 2;
                } else {
                    try output.writeByte(spec[i]);
                    i += 1;
                }
            }
            try output.writeByte('\n');
        } else {
            try output.print("{s}: {s}\n", .{ gd, msg });
        }
    }
}

fn writeStashCommitObj(
    repo: Repo,
    tree_oid: objects.Oid,
    parents: []const objects.Oid,
    message: []const u8,
) !objects.Oid {
    var buf: std.Io.Writer.Allocating = .init(repo.allocator);
    defer buf.deinit();
    try buf.writer.print("tree {s}\n", .{objects.formatOid(tree_oid)});
    for (parents) |p| {
        try buf.writer.print("parent {s}\n", .{objects.formatOid(p)});
    }
    const ts: i64 = @intCast(std.Io.Timestamp.now(repo.io, .real).toSeconds());
    try buf.writer.print("author ugit <ugit@local> {d} +0000\n", .{ts});
    try buf.writer.print("committer ugit <ugit@local> {d} +0000\n\n{s}\n", .{ ts, message });
    return repo.storeObject(.commit, buf.written());
}

fn stashPushCommand(repo: Repo, args: []const []const u8) !void {
    var include_untracked = false;
    var custom_msg: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-u") or std.mem.eql(u8, arg, "--include-untracked")) {
            include_untracked = true;
        } else if (std.mem.eql(u8, arg, "-m")) {
            i += 1;
            custom_msg = args[i];
        }
    }
    const head_oid = try repo.resolve("HEAD");
    const head_obj = try repo.object(head_oid);
    defer repo.allocator.free(head_obj.data);
    const head_commit = try graph.parseCommit(head_obj.data);

    const head_branch = try repo.head();
    defer if (head_branch) |b| repo.allocator.free(b);
    const branch_short = if (head_branch) |b| (if (std.mem.startsWith(u8, b, "refs/heads/")) b[11..] else b) else "(no branch)";
    const end_subj = std.mem.findScalar(u8, head_commit.message, '\n') orelse head_commit.message.len;
    const head_subj = std.mem.trimEnd(u8, head_commit.message[0..end_subj], "\r");
    var msg_buf: [512]u8 = @splat(0);
    const stash_msg = if (custom_msg) |m|
        (std.mem.print(&msg_buf, "On {s}: {s}", .{ branch_short, m }) catch m)
    else
        (std.mem.print(&msg_buf, "WIP on {s}: {s} {s}", .{ branch_short, objects.formatOid(head_oid)[0..7], head_subj }) catch "WIP");

    const index_tree_oid = try stage.writeTree(repo);
    const index_commit_oid = try writeStashCommitObj(repo, index_tree_oid, &.{head_oid}, "index on stash");

    if (include_untracked) {
        try stage.add(repo, true, &.{});
    } else {
        const orig_index = try worktree.index(repo);
        defer worktree.free(repo, orig_index);
        var path_list: std.ArrayList([]const u8) = .empty;
        defer path_list.deinit(repo.allocator);
        for (orig_index) |e| {
            if (!e.ignoresWorktree()) try path_list.append(repo.allocator, e.path);
        }
        if (path_list.items.len > 0) {
            try stage.add(repo, false, path_list.items);
        }
    }
    const wt_tree_oid = try stage.writeTree(repo);
    const wt_commit_oid = try writeStashCommitObj(repo, wt_tree_oid, &.{ head_oid, index_commit_oid }, stash_msg);

    const prev_stash: objects.Oid = repo.resolveExactRef("refs/stash") catch @splat(0);
    var oid_buf: [41]u8 = undefined;
    try repo.write("refs/stash", try std.mem.print(&oid_buf, "{s}\n", .{objects.formatOid(wt_commit_oid)}));

    const prev_log = repo.read("logs/refs/stash") catch |err| switch (err) {
        error.FileNotFound => try repo.allocator.alloc(u8, 0),
        else => return err,
    };
    defer repo.allocator.free(prev_log);
    const ts: i64 = @intCast(std.Io.Timestamp.now(repo.io, .real).toSeconds());
    var log_out: std.Io.Writer.Allocating = .init(repo.allocator);
    defer log_out.deinit();
    try log_out.writer.writeAll(prev_log);
    try log_out.writer.print("{s} {s} ugit <ugit@local> {d} +0000\t{s}\n", .{
        objects.formatOid(prev_stash),
        objects.formatOid(wt_commit_oid),
        ts,
        stash_msg,
    });
    try repo.write("logs/refs/stash", log_out.written());

    try mutate.reset(repo, head_oid, true, true);
    if (include_untracked) {
        try mutate.clean(repo);
    }
}

fn stashPopCommand(repo: Repo, args: []const []const u8) !void {
    var target_idx: usize = 0;
    var seen_target = false;
    for (args) |arg| {
        if (arg.len > 0 and arg[0] != '-') {
            if (seen_target) return error.InvalidArguments;
            if (std.mem.startsWith(u8, arg, "stash@{") and std.mem.endsWith(u8, arg, "}")) {
                const num_str = arg["stash@{".len .. arg.len - 1];
                target_idx = std.fmt.parseInt(usize, num_str, 10) catch return error.InvalidArguments;
                seen_target = true;
            } else {
                return error.InvalidArguments;
            }
        }
    }
    const log_bytes = repo.read("logs/refs/stash") catch |err| switch (err) {
        error.FileNotFound => return error.UnknownRef,
        else => return err,
    };
    defer repo.allocator.free(log_bytes);

    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(repo.allocator);
    var it = std.mem.splitScalar(u8, log_bytes, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) continue;
        try lines.append(repo.allocator, line);
    }
    if (target_idx >= lines.items.len) return error.UnknownRef;
    const line_idx = lines.items.len - 1 - target_idx;
    const entry_line = lines.items[line_idx];
    if (entry_line.len < 81) return error.InvalidRef;
    const stash_oid = try objects.parseOid(entry_line[41..81]);

    const stash_entries = try worktree.tree(repo, stash_oid);
    defer worktree.free(repo, stash_entries);
    {
        const cur_index = try worktree.index(repo);
        defer worktree.free(repo, cur_index);
        _ = try sparse.carryOver(repo, stash_entries, cur_index);
    }
    for (stash_entries) |entry| {
        if (entry.skipWorktree()) continue;
        if (!worktree.validPath(entry.path)) return error.UnsafeTreePath;
        const blob = try repo.object(entry.oid);
        defer repo.allocator.free(blob.data);
        if (blob.kind != .blob) continue;
        try worktree.install(repo, entry, blob.data);
    }

    _ = lines.orderedRemove(line_idx);
    if (lines.items.len == 0) {
        repo.deleteRef("refs/stash") catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
        repo.git.deleteFile(repo.io, "logs/refs/stash") catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    } else {
        var new_log: std.Io.Writer.Allocating = .init(repo.allocator);
        defer new_log.deinit();
        for (lines.items) |l| {
            try new_log.writer.writeAll(l);
            try new_log.writer.writeByte('\n');
        }
        try repo.write("logs/refs/stash", new_log.written());
        const top_line = lines.items[lines.items.len - 1];
        if (top_line.len >= 81) {
            var oid_buf: [41]u8 = undefined;
            try repo.write("refs/stash", try std.mem.print(&oid_buf, "{s}\n", .{top_line[41..81]}));
        }
    }
}

fn stashCommand(repo: Repo, args: []const []const u8, output: *std.Io.Writer) !void {
    if (std.mem.eql(u8, args[0], "list")) {
        try stashListCommand(repo, args[1..], output);
    } else if (std.mem.eql(u8, args[0], "push")) {
        try stashPushCommand(repo, args[1..]);
    } else if (std.mem.eql(u8, args[0], "pop")) {
        try stashPopCommand(repo, args[1..]);
    } else {
        return error.InvalidArguments;
    }
}
