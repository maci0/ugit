// SPDX-License-Identifier: GPL-3.0-only
//! The updater's version, changelog and tag output formats.
const std = @import("std");
const Repo = @import("Repo.zig");
const objects = @import("objects.zig");
const graph = @import("graph.zig");
const worktree = @import("worktree.zig");
const diff = @import("diff.zig");

pub const log_format: []const u8 = "sha:%H%x1Dauthor:%an%x1Ddate:%ct%x1Dsubject:%s%x1Dmessage:%b%x1E";
pub const ref_format: []const u8 = "%(if)%(*objecttype)%(then)%(*objecttype) %(*objectname)%(else)%(objecttype) %(objectname)%(end) %(refname)";
pub const tab_ref_format: []const u8 = "%(refname)%09%(objectname)";

fn dirty(repo: Repo) !bool {
    const idx = try worktree.indexWithMeta(repo);
    defer worktree.free(repo, idx.entries);
    const head = try worktree.tree(repo, try repo.resolve("HEAD"));
    defer worktree.free(repo, head);
    if (idx.entries.len != head.len) return true;
    var dir_cache = worktree.DirCache.init(repo);
    defer dir_cache.deinit();
    for (idx.entries, head) |entry, original| {
        if (!std.mem.eql(u8, entry.path, original.path) or !std.mem.eql(u8, &entry.oid, &original.oid) or entry.mode != original.mode) return true;
        const inspected = try worktree.inspectEntry(repo, &dir_cache, entry, idx.mtime_ns);
        const actual_mode = inspected.mode orelse return true;
        if (actual_mode != entry.mode) return true;
        const actual = inspected.oid orelse return true;
        if (!std.mem.eql(u8, &actual, &entry.oid)) return true;
    }
    return false;
}

fn has(args: []const []const u8, expected: []const u8) bool {
    for (args) |arg| if (std.mem.eql(u8, arg, expected)) return true;
    return false;
}

const TagInfo = struct {
    commit: objects.Oid,
    annotated: bool,
    tagger_time: i64,
};

/// Reads each tag object at most once; short-circuits when an OID is already in `cg`.
fn inspectTag(repo: Repo, cg: *const graph.CommitGraph, start: objects.Oid) !?TagInfo {
    if (cg.contains(start)) {
        return .{ .commit = start, .annotated = false, .tagger_time = 0 };
    }
    var oid = start;
    var annotated = false;
    var tagger_time: i64 = 0;
    for (0..16) |depth| {
        const object = try repo.object(oid);
        defer repo.allocator.free(object.data);
        switch (object.kind) {
            .commit => return .{ .commit = oid, .annotated = annotated, .tagger_time = tagger_time },
            .tag => {
                if (depth == 0) {
                    annotated = true;
                    tagger_time = try tagTimestamp(object.data);
                }
                if (!std.mem.startsWith(u8, object.data, "object ") or object.data.len < 48 or object.data[47] != '\n') return error.InvalidTag;
                oid = try objects.parseOid(object.data[7..47]);
                if (cg.contains(oid)) {
                    return .{ .commit = oid, .annotated = annotated, .tagger_time = tagger_time };
                }
            },
            .blob, .tree => return null,
        }
    }
    return error.TagChainTooDeep;
}

pub fn describe(repo: Repo, args: []const []const u8, out: *std.Io.Writer) !void {
    var name: []const u8 = "HEAD";
    var abbrev: usize = 7;
    for (args) |arg| {
        if (std.mem.startsWith(u8, arg, "--abbrev=")) {
            abbrev = try std.fmt.parseInt(usize, arg[9..], 10);
            if (abbrev == 0 or abbrev > 40) return error.InvalidArguments;
        } else if (arg[0] != '-') name = arg;
    }
    const target_oid = try repo.resolve(name);
    var cg = try graph.CommitGraph.build(repo, target_oid);
    defer cg.deinit(repo.allocator);
    const oid = cg.nodes[0].oid;

    const refs = try repo.refs();
    defer repo.freeRefs(refs);
    var best: ?[]const u8 = null;
    var best_count: usize = graph.max_commits;
    var best_annotated = false;
    var best_timestamp: i64 = std.math.minInt(i64);
    std.mem.sort(Repo.Ref, refs, {}, struct {
        fn less(_: void, a: Repo.Ref, b: Repo.Ref) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.less);
    for (refs) |ref| {
        if (!std.mem.startsWith(u8, ref.name, "refs/tags/")) continue;
        const info = try inspectTag(repo, &cg, ref.oid) orelse continue;
        if (!cg.contains(info.commit)) continue;
        const distance = (try cg.distanceFrom(repo.allocator, info.commit)) orelse continue;
        const annotated = info.annotated;
        const timestamp = if (annotated) info.tagger_time else 0;
        const preferred_tag = annotated and (!best_annotated or timestamp > best_timestamp);
        if (best == null or distance < best_count or (distance == best_count and preferred_tag)) {
            best = ref.name[10..];
            best_count = distance;
            best_annotated = annotated;
            best_timestamp = timestamp;
        }
    }
    if (best) |tag| {
        try out.writeAll(tag);
        if (best_count != 0 or has(args, "--long")) try out.print("-{d}-g{s}", .{ best_count, objects.formatOid(oid)[0..abbrev] });
    } else if (has(args, "--always")) {
        try out.writeAll(objects.formatOid(oid)[0..abbrev]);
    } else return error.NoTags;
    if (has(args, "--dirty") and try dirty(repo)) try out.writeAll("-dirty");
    try out.writeByte('\n');
}

const LogColor = enum(u1) {
    included,
    excluded,
};

const LogNode = struct {
    oid: objects.Oid,
    time: i64,
    parent_start: usize,
    parent_count: u8,
    color: LogColor,
    in_heap: bool,
    pushed_excluded: bool,
    expanded_excluded: bool,
    data: ?[]u8,
};

const LogHeapItem = struct {
    idx: u32,
    time: i64,
    excluded: bool,
};

fn logHeapHigher(a: LogHeapItem, b: LogHeapItem) bool {
    if (a.time != b.time) return a.time > b.time;
    return a.excluded and !b.excluded;
}

fn logHeapSiftUp(items: []LogHeapItem) void {
    var i = items.len - 1;
    while (i > 0) {
        const parent_idx = (i - 1) / 2;
        if (!logHeapHigher(items[i], items[parent_idx])) break;
        std.mem.swap(LogHeapItem, &items[parent_idx], &items[i]);
        i = parent_idx;
    }
}

fn logHeapPush(allocator: std.mem.Allocator, heap: *std.ArrayList(LogHeapItem), item: LogHeapItem) !void {
    try heap.append(allocator, item);
    logHeapSiftUp(heap.items);
}

fn logHeapPop(heap: *std.ArrayList(LogHeapItem)) ?LogHeapItem {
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
        if (right < heap.items.len and logHeapHigher(heap.items[right], heap.items[left])) {
            best = right;
        }
        if (!logHeapHigher(heap.items[best], heap.items[i])) break;
        std.mem.swap(LogHeapItem, &heap.items[i], &heap.items[best]);
        i = best;
    }
    return top;
}

fn writeCommitLog(out: *std.Io.Writer, oid: objects.Oid, data: []const u8) !void {
    const commit = try graph.parseCommit(data);
    const end_subject = std.mem.find(u8, commit.message, "\n\n") orelse commit.message.len;
    const subject = std.mem.trim(u8, commit.message[0..end_subject], "\n");
    const body = if (end_subject < commit.message.len) commit.message[end_subject + 2 ..] else "";
    try out.print("sha:{s}\x1dauthor:{s}\x1ddate:{d}\x1dsubject:", .{ objects.formatOid(oid), commit.author, commit.timestamp });
    var pos: usize = 0;
    while (pos < subject.len) {
        const nl = std.mem.findScalarPos(u8, subject, pos, '\n') orelse subject.len;
        try out.writeAll(subject[pos..nl]);
        if (nl == subject.len) break;
        try out.writeByte(' ');
        pos = nl + 1;
    }
    try out.print("\x1dmessage:{s}\x1e\n", .{body});
}

fn writeCommitOneline(out: *std.Io.Writer, oid: objects.Oid, data: []const u8) !void {
    const commit = try graph.parseCommit(data);
    const end_subject = std.mem.find(u8, commit.message, "\n\n") orelse commit.message.len;
    const subject = std.mem.trim(u8, commit.message[0..end_subject], "\r\n");
    const hex = objects.formatOid(oid);
    try out.print("{s} ", .{hex[0..7]});
    var pos: usize = 0;
    while (pos < subject.len) {
        const nl = std.mem.findScalarPos(u8, subject, pos, '\n') orelse subject.len;
        try out.writeAll(std.mem.trimEnd(u8, subject[pos..nl], "\r"));
        if (nl == subject.len) break;
        try out.writeByte(' ');
        pos = nl + 1;
    }
    try out.writeByte('\n');
}

const LogFormat = enum {
    moonraker,
    oneline,
    subject,
    raw_body,
};

fn writeCommitSubject(out: *std.Io.Writer, data: []const u8) !void {
    const commit = try graph.parseCommit(data);
    const end_subject = std.mem.find(u8, commit.message, "\n\n") orelse commit.message.len;
    const subject = std.mem.trim(u8, commit.message[0..end_subject], "\r\n");
    var pos: usize = 0;
    while (pos < subject.len) {
        const nl = std.mem.findScalarPos(u8, subject, pos, '\n') orelse subject.len;
        try out.writeAll(std.mem.trimEnd(u8, subject[pos..nl], "\r"));
        if (nl == subject.len) break;
        try out.writeByte(' ');
        pos = nl + 1;
    }
    try out.writeByte('\n');
}

fn writeCommitRawBody(out: *std.Io.Writer, data: []const u8) !void {
    const commit = try graph.parseCommit(data);
    try out.writeAll(commit.message);
    try out.writeByte('\n');
}

pub fn log(repo: Repo, args: []const []const u8, quote_path: bool, out: *std.Io.Writer) !void {
    var expression: []const u8 = "";
    var format: LogFormat = .moonraker;
    var format_explicit = false;
    var oneline = false;
    var log_diff_mode: diff.LogDiffMode = .none;
    var has_limit = false;
    var limit: usize = 100;
    var since_time: ?i64 = null;
    var after_end_of_options = false;
    var pathspec_args: []const []const u8 = &.{};
    var arg_i: usize = 0;
    while (arg_i < args.len) : (arg_i += 1) {
        const arg = args[arg_i];
        if (std.mem.eql(u8, arg, "--")) {
            pathspec_args = args[arg_i + 1 ..];
            break;
        }
        if (after_end_of_options) {
            expression = arg;
            continue;
        }
        if (std.mem.eql(u8, arg, "--end-of-options")) {
            after_end_of_options = true;
            continue;
        }
        if (arg[0] != '-') {
            expression = arg;
        } else if (std.mem.eql(u8, arg, "--oneline")) {
            oneline = true;
        } else if (std.mem.eql(u8, arg, "--stat")) {
            log_diff_mode = .stat;
        } else if (std.mem.eql(u8, arg, "--name-only")) {
            log_diff_mode = .name_only;
        } else if (std.mem.eql(u8, arg, "--name-status")) {
            log_diff_mode = .name_status;
        } else if (std.mem.eql(u8, arg, "--no-color")) {
            continue;
        } else if (std.mem.eql(u8, arg, "-1")) {
            limit = 1;
            has_limit = true;
        } else if (std.mem.eql(u8, arg, "-n")) {
            if (arg_i + 1 >= args.len) return error.InvalidArguments;
            arg_i += 1;
            limit = try std.fmt.parseInt(usize, args[arg_i], 10);
            if (limit > graph.max_commits) return error.TooManyCommits;
            has_limit = true;
        } else if (std.mem.startsWith(u8, arg, "--format=")) {
            const spec = arg[9..];
            if (std.mem.eql(u8, spec, log_format)) {
                format = .moonraker;
            } else if (std.mem.eql(u8, spec, "%s")) {
                format = .subject;
            } else if (std.mem.eql(u8, spec, "%B")) {
                format = .raw_body;
            } else {
                return error.UnsupportedFormat;
            }
            format_explicit = true;
        } else if (std.mem.startsWith(u8, arg, "--since=")) {
            since_time = try std.fmt.parseInt(i64, arg["--since=".len..], 10);
        } else if (std.mem.startsWith(u8, arg, "--max-count=")) {
            limit = try std.fmt.parseInt(usize, arg[12..], 10);
            if (limit > graph.max_commits) return error.TooManyCommits;
            has_limit = true;
        }
    }
    const summary_mode = oneline or log_diff_mode != .none;
    if (summary_mode and !format_explicit) format = .oneline;
    const allow_single_rev = summary_mode or format != .moonraker or since_time != null or has_limit;
    if (allow_single_rev and !has_limit) limit = graph.max_commits;
    if (allow_single_rev and expression.len == 0) expression = "HEAD";
    const pathspecs = try diff.Pathspecs.parse(pathspec_args);

    var base_peeled_oid: ?objects.Oid = null;
    var base_data: ?[]u8 = null;
    defer if (base_data) |bytes| repo.allocator.free(bytes);

    var tip_spec: []const u8 = expression;
    if (std.mem.find(u8, expression, "..")) |dots| {
        const base_spec = if (dots == 0) "HEAD" else expression[0..dots];
        tip_spec = if (dots + 2 >= expression.len) "HEAD" else expression[dots + 2 ..];
        const base_raw = try graph.resolveRev(repo, base_spec);
        const base_peeled = try graph.peelObject(repo, base_raw);
        base_peeled_oid = base_peeled.oid;
        base_data = base_peeled.object.data;
    } else if (!allow_single_rev) {
        return error.InvalidArguments;
    }

    const tip_raw = try graph.resolveRev(repo, tip_spec);
    const tip_peeled = try graph.peelObject(repo, tip_raw);
    var tip_data: ?[]u8 = tip_peeled.object.data;
    defer if (tip_data) |bytes| repo.allocator.free(bytes);

    if (limit == 0) return;
    if (base_peeled_oid) |b_oid| {
        if (std.mem.eql(u8, &b_oid, &tip_peeled.oid)) return;
    }

    var oid_to_idx: std.AutoHashMapUnmanaged(objects.Oid, u32) = .empty;
    defer oid_to_idx.deinit(repo.allocator);
    var nodes: std.ArrayList(LogNode) = .empty;
    defer {
        for (nodes.items) |node| {
            if (node.data) |bytes| repo.allocator.free(bytes);
        }
        nodes.deinit(repo.allocator);
    }
    var edges: std.ArrayList(objects.Oid) = .empty;
    defer edges.deinit(repo.allocator);
    var heap: std.ArrayList(LogHeapItem) = .empty;
    defer heap.deinit(repo.allocator);

    var header: graph.CommitHeader = undefined;

    if (base_peeled_oid) |b_oid| {
        const b_bytes = base_data orelse return error.InvalidCommit;
        try graph.parseCommitHeader(b_bytes, &header);
        const base_parent_start = edges.items.len;
        try edges.appendSlice(repo.allocator, header.parents[0..header.parent_count]);
        const base_parent_count = std.math.cast(u8, header.parent_count) orelse return error.TooManyParents;
        try nodes.append(repo.allocator, .{
            .oid = b_oid,
            .time = header.committer_time,
            .parent_start = base_parent_start,
            .parent_count = base_parent_count,
            .color = .excluded,
            .in_heap = false,
            .pushed_excluded = true,
            .expanded_excluded = false,
            .data = null,
        });
        try oid_to_idx.put(repo.allocator, b_oid, 0);
        try logHeapPush(repo.allocator, &heap, .{ .idx = 0, .time = header.committer_time, .excluded = true });
    }

    try graph.parseCommitHeader(tip_peeled.object.data, &header);
    const tip_parent_start = edges.items.len;
    try edges.appendSlice(repo.allocator, header.parents[0..header.parent_count]);
    const tip_parent_count = std.math.cast(u8, header.parent_count) orelse return error.TooManyParents;
    const tip_idx = std.math.cast(u32, nodes.items.len) orelse return error.TooManyCommits;
    try nodes.ensureUnusedCapacity(repo.allocator, 1);
    const owned_tip_data = tip_data;
    tip_data = null;
    nodes.appendAssumeCapacity(.{
        .oid = tip_peeled.oid,
        .time = header.committer_time,
        .parent_start = tip_parent_start,
        .parent_count = tip_parent_count,
        .color = .included,
        .in_heap = true,
        .pushed_excluded = false,
        .expanded_excluded = false,
        .data = owned_tip_data,
    });
    try oid_to_idx.put(repo.allocator, tip_peeled.oid, tip_idx);
    try logHeapPush(repo.allocator, &heap, .{ .idx = tip_idx, .time = header.committer_time, .excluded = false });

    var included_in_heap: usize = 1;
    var emitted: usize = 0;
    const max_pops = graph.max_commits * 2;
    for (0..max_pops) |_| {
        if (included_in_heap == 0 or emitted >= limit) return;
        const item = logHeapPop(&heap) orelse return;
        const idx = item.idx;
        if (item.excluded) {
            if (nodes.items[idx].expanded_excluded) continue;
            nodes.items[idx].expanded_excluded = true;
            const p_start = nodes.items[idx].parent_start;
            const p_count: usize = nodes.items[idx].parent_count;
            for (0..p_count) |p_i| {
                const parent_oid = edges.items[p_start + p_i];
                if (oid_to_idx.get(parent_oid)) |p_idx| {
                    if (nodes.items[p_idx].color == .included) {
                        nodes.items[p_idx].color = .excluded;
                        if (nodes.items[p_idx].data) |bytes| {
                            repo.allocator.free(bytes);
                            nodes.items[p_idx].data = null;
                        }
                        if (nodes.items[p_idx].in_heap) {
                            included_in_heap -= 1;
                        }
                    }
                    if (!nodes.items[p_idx].pushed_excluded) {
                        nodes.items[p_idx].pushed_excluded = true;
                        try logHeapPush(repo.allocator, &heap, .{
                            .idx = p_idx,
                            .time = nodes.items[p_idx].time,
                            .excluded = true,
                        });
                    }
                } else {
                    if (included_in_heap == 0) break;
                    if (nodes.items.len >= graph.max_commits) return error.TooManyCommits;
                    const object = try repo.object(parent_oid);
                    defer repo.allocator.free(object.data);
                    if (object.kind != .commit) return error.NotCommit;
                    try graph.parseCommitHeader(object.data, &header);
                    const new_idx = std.math.cast(u32, nodes.items.len) orelse return error.TooManyCommits;
                    const new_parent_start = edges.items.len;
                    try edges.appendSlice(repo.allocator, header.parents[0..header.parent_count]);
                    const new_parent_count = std.math.cast(u8, header.parent_count) orelse return error.TooManyParents;
                    try nodes.append(repo.allocator, .{
                        .oid = parent_oid,
                        .time = header.committer_time,
                        .parent_start = new_parent_start,
                        .parent_count = new_parent_count,
                        .color = .excluded,
                        .in_heap = false,
                        .pushed_excluded = true,
                        .expanded_excluded = false,
                        .data = null,
                    });
                    try oid_to_idx.put(repo.allocator, parent_oid, new_idx);
                    try logHeapPush(repo.allocator, &heap, .{
                        .idx = new_idx,
                        .time = header.committer_time,
                        .excluded = true,
                    });
                }
            }
        } else {
            nodes.items[idx].in_heap = false;
            if (nodes.items[idx].color == .excluded) continue;
            included_in_heap -= 1;
            const commit_data = nodes.items[idx].data orelse return error.InvalidCommit;
            defer {
                repo.allocator.free(commit_data);
                nodes.items[idx].data = null;
            }
            const time_ok = if (since_time) |since| nodes.items[idx].time >= since else true;
            const should_emit = time_ok and (if (pathspecs.len == 0)
                true
            else
                try diff.commitTouchesPathspecs(repo, nodes.items[idx].oid, &pathspecs));
            if (should_emit) {
                switch (format) {
                    .moonraker => try writeCommitLog(out, nodes.items[idx].oid, commit_data),
                    .oneline => {
                        try writeCommitOneline(out, nodes.items[idx].oid, commit_data);
                        if (log_diff_mode != .none) {
                            try diff.writeCommitDiff(repo, nodes.items[idx].oid, log_diff_mode, &pathspecs, quote_path, out);
                        }
                    },
                    .subject => {
                        try writeCommitSubject(out, commit_data);
                        if (log_diff_mode != .none) {
                            try diff.writeCommitDiff(repo, nodes.items[idx].oid, log_diff_mode, &pathspecs, quote_path, out);
                        }
                    },
                    .raw_body => {
                        try writeCommitRawBody(out, commit_data);
                        if (log_diff_mode != .none) {
                            try diff.writeCommitDiff(repo, nodes.items[idx].oid, log_diff_mode, &pathspecs, quote_path, out);
                        }
                    },
                }
                emitted += 1;
                if (emitted >= limit) return;
            }
            const p_start = nodes.items[idx].parent_start;
            const p_count: usize = nodes.items[idx].parent_count;
            for (0..p_count) |p_i| {
                const parent_oid = edges.items[p_start + p_i];
                if (oid_to_idx.contains(parent_oid)) continue;
                if (nodes.items.len >= graph.max_commits) return error.TooManyCommits;
                const object = try repo.object(parent_oid);
                errdefer repo.allocator.free(object.data);
                if (object.kind != .commit) return error.NotCommit;
                try graph.parseCommitHeader(object.data, &header);
                const new_idx = std.math.cast(u32, nodes.items.len) orelse return error.TooManyCommits;
                const new_parent_start = edges.items.len;
                try edges.appendSlice(repo.allocator, header.parents[0..header.parent_count]);
                const new_parent_count = std.math.cast(u8, header.parent_count) orelse return error.TooManyParents;
                try nodes.ensureUnusedCapacity(repo.allocator, 1);
                try oid_to_idx.ensureUnusedCapacity(repo.allocator, 1);
                try heap.ensureUnusedCapacity(repo.allocator, 1);
                nodes.appendAssumeCapacity(.{
                    .oid = parent_oid,
                    .time = header.committer_time,
                    .parent_start = new_parent_start,
                    .parent_count = new_parent_count,
                    .color = .included,
                    .in_heap = true,
                    .pushed_excluded = false,
                    .expanded_excluded = false,
                    .data = object.data,
                });
                oid_to_idx.putAssumeCapacity(parent_oid, new_idx);
                heap.appendAssumeCapacity(.{
                    .idx = new_idx,
                    .time = header.committer_time,
                    .excluded = false,
                });
                logHeapSiftUp(heap.items);
                included_in_heap += 1;
            }
        }
    }
    return error.TooManyCommits;
}

fn matchesRefPrefix(name: []const u8, prefix: []const u8) bool {
    if (prefix.len == 0) return true;
    const trimmed = std.mem.trimEnd(u8, prefix, "/");
    if (trimmed.len == 0) return true;
    if (!std.mem.startsWith(u8, name, trimmed)) return false;
    return name.len == trimmed.len or name[trimmed.len] == '/';
}

pub fn tags(repo: Repo, args: []const []const u8, out: *std.Io.Writer) !void {
    var count: usize = 0;
    var has_count = false;
    var contains: []const u8 = "HEAD";
    var merged: []const u8 = "HEAD";
    var tab_mode = false;
    var prefix: []const u8 = "";
    for (args) |arg| {
        if (std.mem.startsWith(u8, arg, "--count=")) {
            count = try std.fmt.parseInt(usize, arg[8..], 10);
            has_count = true;
        } else if (std.mem.startsWith(u8, arg, "--contains=")) {
            contains = arg[11..];
        } else if (std.mem.startsWith(u8, arg, "--merged=")) {
            merged = arg[9..];
        } else if (std.mem.startsWith(u8, arg, "--format=")) {
            const spec = arg[9..];
            if (std.mem.eql(u8, spec, ref_format)) {
                tab_mode = false;
            } else if (std.mem.eql(u8, spec, tab_ref_format)) {
                tab_mode = true;
            } else {
                return error.UnsupportedFormat;
            }
        } else if (std.mem.startsWith(u8, arg, "--sort=")) {
            if (!std.mem.eql(u8, arg[7..], "-creatordate")) return error.UnsupportedSort;
        } else if (arg[0] != '-') {
            prefix = arg;
        } else {
            return error.InvalidArguments;
        }
    }

    if (tab_mode) {
        const limit: usize = if (has_count and count != 0) count else Repo.max_refs;
        if (limit > Repo.max_refs) return error.TooManyRefs;
        const refs = try repo.refs();
        defer repo.freeRefs(refs);
        std.mem.sort(Repo.Ref, refs, {}, struct {
            fn less(_: void, a: Repo.Ref, b: Repo.Ref) bool {
                return std.mem.order(u8, a.name, b.name) == .lt;
            }
        }.less);
        var emitted: usize = 0;
        for (refs) |ref| {
            if (!matchesRefPrefix(ref.name, prefix)) continue;
            if (emitted >= limit) break;
            try out.print("{s}\t{s}\n", .{ ref.name, objects.formatOid(ref.oid) });
            emitted += 1;
        }
        return;
    }

    if (!std.mem.eql(u8, prefix, "refs/tags")) return error.InvalidArguments;
    if (!has_count) count = 100;
    if (count == 0) count = Repo.max_refs;
    if (count > Repo.max_refs) return error.TooManyRefs;
    const start = try graph.peel(repo, try graph.resolveRev(repo, contains));
    const tip = try graph.resolveRev(repo, merged);
    var cg = try graph.CommitGraph.build(repo, tip);
    defer cg.deinit(repo.allocator);
    const descendants = try cg.descendantsOf(repo.allocator, start);
    defer repo.allocator.free(descendants);

    const refs = try repo.refs();
    defer repo.freeRefs(refs);
    const Tag = struct { ref: Repo.Ref, commit: objects.Oid, time: i64 };
    var selected: std.ArrayList(Tag) = .empty;
    defer selected.deinit(repo.allocator);
    for (refs) |ref| {
        if (!std.mem.startsWith(u8, ref.name, "refs/tags/")) continue;
        const info = try inspectTag(repo, &cg, ref.oid) orelse continue;
        const idx = cg.indexOf(info.commit) orelse continue;
        if (!descendants[idx]) continue;
        const timestamp = if (info.annotated) info.tagger_time else cg.nodes[idx].committer_time;
        try selected.append(repo.allocator, .{ .ref = ref, .commit = info.commit, .time = timestamp });
    }
    std.mem.sort(Tag, selected.items, {}, struct {
        fn less(_: void, a: Tag, b: Tag) bool {
            if (a.time != b.time) return a.time > b.time;
            return std.mem.order(u8, a.ref.name, b.ref.name) == .lt;
        }
    }.less);
    for (selected.items[0..@min(count, selected.items.len)]) |tag| try out.print("commit {s} {s}\n", .{ objects.formatOid(tag.commit), tag.ref.name });
}

fn tagTimestamp(data: []const u8) !i64 {
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "tagger ")) continue;
        const end_email = std.mem.find(u8, line, "> ") orelse return error.InvalidTag;
        const tail = line[end_email + 2 ..];
        const space = std.mem.findScalar(u8, tail, ' ') orelse return error.InvalidTag;
        return std.fmt.parseInt(i64, tail[0..space], 10);
    }
    return 0;
}
