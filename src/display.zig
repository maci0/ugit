// SPDX-License-Identifier: GPL-3.0-only
//! The updater's version, changelog and tag output formats.
const std = @import("std");
const Repo = @import("Repo.zig");
const objects = @import("objects.zig");
const graph = @import("graph.zig");
const worktree = @import("worktree.zig");
const diff = @import("diff.zig");
const config = @import("config.zig");
const worktrees = @import("worktrees.zig");
const commit_graph = @import("commit_graph.zig");
const pack = @import("pack.zig");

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

const DescribeTagRef = struct {
    name: []const u8,
    tag_oid: objects.Oid,
    commit_oid: objects.Oid,
    annotated: bool,
};

const DescribeHeapItem = struct {
    cg_idx: u32,
    time: i64,
};

fn describeHeapPush(allocator: std.mem.Allocator, heap: *std.ArrayList(DescribeHeapItem), item: DescribeHeapItem) !void {
    try heap.append(allocator, item);
    var i = heap.items.len - 1;
    while (i > 0) {
        const parent = (i - 1) >> 1;
        if (heap.items[parent].time >= item.time) break;
        heap.items[i] = heap.items[parent];
        i = parent;
    }
    heap.items[i] = item;
}

fn describeHeapPop(heap: *std.ArrayList(DescribeHeapItem)) ?DescribeHeapItem {
    if (heap.items.len == 0) return null;
    const top = heap.items[0];
    const last = heap.pop() orelse return top;
    const len = heap.items.len;
    if (len == 0) return top;
    var i: usize = 0;
    while ((i << 1) + 1 < len) {
        var best = (i << 1) + 1;
        if (best + 1 < len and heap.items[best + 1].time > heap.items[best].time) {
            best += 1;
        }
        if (last.time >= heap.items[best].time) break;
        heap.items[i] = heap.items[best];
        i = best;
    }
    heap.items[i] = last;
    return top;
}

fn describeTagTimestamp(repo: Repo, tag_oid: objects.Oid) !i64 {
    const obj = try repo.object(tag_oid);
    defer repo.allocator.free(obj.data);
    if (obj.kind != .tag) return 0;
    return tagTimestamp(obj.data) catch 0;
}

fn describeCommitGraph(
    repo: Repo,
    cg_chain: *commit_graph.Chain,
    target_oid: objects.Oid,
    target_idx: u32,
    args: []const []const u8,
    abbrev: usize,
    out: *std.Io.Writer,
) !bool {
    const ref_details = try repo.refsWithSymrefsFiltered(&.{"refs/tags"});
    defer repo.freeRefDetails(ref_details);
    if (ref_details.len == 0) return false;

    var tag_by_oid: std.AutoHashMapUnmanaged(objects.Oid, DescribeTagRef) = .empty;
    defer tag_by_oid.deinit(repo.allocator);
    try tag_by_oid.ensureTotalCapacity(repo.allocator, std.math.cast(u32, ref_details.len) orelse return false);

    for (ref_details) |ref| {
        if (!std.mem.startsWith(u8, ref.name, "refs/tags/")) continue;
        const short_name = ref.name[10..];
        var commit_oid: objects.Oid = @splat(0);
        var annotated = false;
        if (ref.peeled_oid) |peeled| {
            commit_oid = peeled;
            annotated = true;
        } else if ((try cg_chain.lookupIndex(repo.allocator, repo.io, repo.common, ref.oid)) != null) {
            commit_oid = ref.oid;
            annotated = false;
        } else {
            const obj = repo.object(ref.oid) catch continue;
            defer repo.allocator.free(obj.data);
            switch (obj.kind) {
                .commit => {
                    commit_oid = ref.oid;
                    annotated = false;
                },
                .tag => {
                    commit_oid = graph.peel(repo, ref.oid) catch continue;
                    annotated = true;
                },
                .tree, .blob => continue,
            }
        }
        if (tag_by_oid.getPtr(commit_oid)) |existing| {
            if (annotated and !existing.annotated) {
                existing.* = .{ .name = short_name, .tag_oid = ref.oid, .commit_oid = commit_oid, .annotated = true };
            } else if (annotated and existing.annotated) {
                const new_ts = try describeTagTimestamp(repo, ref.oid);
                const old_ts = try describeTagTimestamp(repo, existing.tag_oid);
                if (new_ts > old_ts or (new_ts == old_ts and std.mem.order(u8, short_name, existing.name) == .lt)) {
                    existing.* = .{ .name = short_name, .tag_oid = ref.oid, .commit_oid = commit_oid, .annotated = true };
                }
            } else if (!annotated and !existing.annotated and std.mem.order(u8, short_name, existing.name) == .lt) {
                existing.* = .{ .name = short_name, .tag_oid = ref.oid, .commit_oid = commit_oid, .annotated = false };
            }
        } else {
            tag_by_oid.putAssumeCapacity(commit_oid, .{
                .name = short_name,
                .tag_oid = ref.oid,
                .commit_oid = commit_oid,
                .annotated = annotated,
            });
        }
    }

    if (tag_by_oid.count() == 0) return false;

    if (tag_by_oid.get(target_oid)) |exact| {
        try out.writeAll(exact.name);
        if (has(args, "--long")) try out.print("-0-g{s}", .{objects.formatOid(target_oid)[0..abbrev]});
        if (has(args, "--dirty") and try dirty(repo)) try out.writeAll("-dirty");
        try out.writeByte('\n');
        return true;
    }

    var visited: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer visited.deinit(repo.allocator);
    var heap: std.ArrayList(DescribeHeapItem) = .empty;
    defer heap.deinit(repo.allocator);

    var fc: commit_graph.FastCommit = undefined;
    if (!try cg_chain.loadFastInto(repo.io, target_idx, &fc)) return false;
    try visited.put(repo.allocator, target_idx, {});
    try describeHeapPush(repo.allocator, &heap, .{ .cg_idx = target_idx, .time = fc.committer_time });

    const DescribeCandidate = struct {
        tag: DescribeTagRef,
        cg_idx: u32,
    };
    var candidates: [4]DescribeCandidate = @splat(.{
        .tag = .{ .name = "", .tag_oid = @splat(0), .commit_oid = @splat(0), .annotated = false },
        .cg_idx = 0,
    });
    var cand_count: usize = 0;
    var first_found_pops: ?usize = null;
    const max_search_pops: usize = 65_536;
    var pops: usize = 0;

    while (pops < max_search_pops) {
        const top = describeHeapPop(&heap) orelse break;
        pops += 1;
        const oid = (try cg_chain.oidAt(repo.io, top.cg_idx)) orelse return false;
        if (tag_by_oid.get(oid)) |tag_ref| {
            if (cand_count < candidates.len) {
                candidates[cand_count] = .{ .tag = tag_ref, .cg_idx = top.cg_idx };
                cand_count += 1;
                if (first_found_pops == null) first_found_pops = pops;
            }
            if (cand_count >= candidates.len) break;
        }
        if (first_found_pops) |fp| {
            if (pops >= fp + 128) break;
        }
        if (!try cg_chain.loadFastInto(repo.io, top.cg_idx, &fc)) return false;
        for (fc.parents[0..fc.parent_count]) |p_idx| {
            const gop = try visited.getOrPut(repo.allocator, p_idx);
            if (!gop.found_existing) {
                var pfc: commit_graph.FastCommit = undefined;
                if (!try cg_chain.loadFastInto(repo.io, p_idx, &pfc)) return false;
                try describeHeapPush(repo.allocator, &heap, .{ .cg_idx = p_idx, .time = pfc.committer_time });
            }
        }
    }

    if (cand_count == 0) return false;

    var best_idx: usize = 0;
    var best_dist: usize = graph.max_commits;
    var best_ts: i64 = std.math.minInt(i64);
    var has_best_ts = false;

    for (candidates[0..cand_count], 0..) |cand, ci| {
        const ab = try graph.aheadBehindFast(repo.allocator, cg_chain, repo.io, cand.cg_idx, target_idx);
        const dist: usize = ab.behind;
        if (ci == 0 or dist < best_dist) {
            best_idx = ci;
            best_dist = dist;
            has_best_ts = false;
        } else if (dist == best_dist) {
            const best_cand = candidates[best_idx].tag;
            if (cand.tag.annotated and !best_cand.annotated) {
                best_idx = ci;
                has_best_ts = false;
            } else if (cand.tag.annotated and best_cand.annotated) {
                if (!has_best_ts) {
                    best_ts = try describeTagTimestamp(repo, best_cand.tag_oid);
                    has_best_ts = true;
                }
                const cand_ts = try describeTagTimestamp(repo, cand.tag.tag_oid);
                if (cand_ts > best_ts or (cand_ts == best_ts and std.mem.order(u8, cand.tag.name, best_cand.name) == .lt)) {
                    best_idx = ci;
                    best_ts = cand_ts;
                }
            } else if (!cand.tag.annotated and !best_cand.annotated and std.mem.order(u8, cand.tag.name, best_cand.name) == .lt) {
                best_idx = ci;
            }
        }
    }

    const winner = candidates[best_idx].tag;
    try out.writeAll(winner.name);
    if (best_dist != 0 or has(args, "--long")) {
        try out.print("-{d}-g{s}", .{ best_dist, objects.formatOid(target_oid)[0..abbrev] });
    }
    if (has(args, "--dirty") and try dirty(repo)) try out.writeAll("-dirty");
    try out.writeByte('\n');
    return true;
}

pub fn describe(repo: Repo, args: []const []const u8, out: *std.Io.Writer) !void {
    var name: []const u8 = "HEAD";
    var abbrev: usize = 7;
    for (args) |arg| {
        if (arg.len == 0) return error.InvalidArguments;
        if (std.mem.startsWith(u8, arg, "--abbrev=")) {
            abbrev = try std.fmt.parseInt(usize, arg[9..], 10);
            if (abbrev == 0 or abbrev > 40) return error.InvalidArguments;
        } else if (arg[0] != '-') name = arg;
    }
    const target_oid = try repo.resolve(name);
    const peeled_target = try graph.peel(repo, target_oid);
    if (repo.cg) |cg_chain| {
        if (try cg_chain.lookupIndex(repo.allocator, repo.io, repo.common, peeled_target)) |target_idx| {
            if (try describeCommitGraph(repo, cg_chain, peeled_target, target_idx, args, abbrev, out)) {
                return;
            }
        }
    }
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
    const item = items[i];
    while (i > 0) {
        const parent_idx = (i - 1) >> 2;
        const parent_item = items[parent_idx];
        if (!logHeapHigher(item, parent_item)) break;
        items[i] = parent_item;
        i = parent_idx;
    }
    items[i] = item;
}

fn logHeapPush(allocator: std.mem.Allocator, heap: *std.ArrayList(LogHeapItem), item: LogHeapItem) !void {
    try heap.append(allocator, item);
    logHeapSiftUp(heap.items);
}

fn logHeapPop(heap: *std.ArrayList(LogHeapItem)) ?LogHeapItem {
    if (heap.items.len == 0) return null;
    const top = heap.items[0];
    const last = heap.pop() orelse return top;
    const len = heap.items.len;
    if (len == 0) return top;
    var i: usize = 0;
    while ((i << 2) + 1 < len) {
        const c0 = (i << 2) + 1;
        var best = c0;
        var best_item = heap.items[c0];
        const end = @min(c0 + 4, len);
        var c = c0 + 1;
        while (c < end) : (c += 1) {
            const cand = heap.items[c];
            if (logHeapHigher(cand, best_item)) {
                best = c;
                best_item = cand;
            }
        }
        if (!logHeapHigher(best_item, last)) break;
        heap.items[i] = best_item;
        i = best;
    }
    heap.items[i] = last;
    return top;
}

fn findDoubleNewline(data: []const u8) ?usize {
    var pos: usize = 0;
    while (pos + 1 < data.len) {
        const nl = std.mem.findScalarPos(u8, data, pos, '\n') orelse return null;
        if (nl + 1 < data.len and data[nl + 1] == '\n') return nl;
        pos = nl + 1;
    }
    return null;
}

fn extractCommitMessage(data: []const u8) ![]const u8 {
    if (!std.mem.startsWith(u8, data, "tree ")) return error.InvalidCommit;
    const sep = findDoubleNewline(data) orelse return error.InvalidCommit;
    return data[sep + 2 ..];
}

fn writeCommitLog(out: *std.Io.Writer, oid: objects.Oid, data: []const u8) !void {
    const commit = try graph.parseCommit(data);
    const end_subject = findDoubleNewline(commit.message) orelse commit.message.len;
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
    const message = try extractCommitMessage(data);
    const end_subject = findDoubleNewline(message) orelse message.len;
    const subject = std.mem.trim(u8, message[0..end_subject], "\r\n");
    const digits = "0123456789abcdef";
    var prefix: [8]u8 = .{
        digits[oid[0] >> 4],
        digits[oid[0] & 0x0f],
        digits[oid[1] >> 4],
        digits[oid[1] & 0x0f],
        digits[oid[2] >> 4],
        digits[oid[2] & 0x0f],
        digits[oid[3] >> 4],
        ' ',
    };
    try out.writeAll(&prefix);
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
    custom,
};

fn writeCommitCustomFormat(out: *std.Io.Writer, oid: objects.Oid, data: []const u8, spec: []const u8, nul_terminated: bool) !void {
    const commit = try graph.parseCommit(data);
    const hex = objects.formatOid(oid);
    const end_subject = findDoubleNewline(commit.message) orelse commit.message.len;
    const subject = std.mem.trim(u8, commit.message[0..end_subject], "\r\n");
    const body = if (end_subject < commit.message.len) commit.message[end_subject + 2 ..] else "";

    var i: usize = 0;
    while (i < spec.len) {
        if (spec[i] != '%') {
            try out.writeByte(spec[i]);
            i += 1;
            continue;
        }
        if (i + 1 >= spec.len) {
            try out.writeByte('%');
            break;
        }
        const next = spec[i + 1];
        if (next == '%') {
            try out.writeByte('%');
            i += 2;
        } else if (next == 'H') {
            try out.writeAll(&hex);
            i += 2;
        } else if (next == 'h') {
            try out.writeAll(hex[0..7]);
            i += 2;
        } else if (next == 's') {
            var pos: usize = 0;
            while (pos < subject.len) {
                const nl = std.mem.findScalarPos(u8, subject, pos, '\n') orelse subject.len;
                try out.writeAll(std.mem.trimEnd(u8, subject[pos..nl], "\r"));
                if (nl == subject.len) break;
                try out.writeByte(' ');
                pos = nl + 1;
            }
            i += 2;
        } else if (next == 'b') {
            try out.writeAll(body);
            i += 2;
        } else if (next == 'B') {
            try out.writeAll(commit.message);
            i += 2;
        } else if (next == 'a' and i + 2 < spec.len) {
            const sub = spec[i + 2];
            if (sub == 'n') {
                try out.writeAll(commit.author);
                i += 3;
            } else if (sub == 'I') {
                var date_buf: [32]u8 = undefined;
                const iso = try diff.formatIsoStrict(commit.author_time, commit.author_tz, &date_buf);
                try out.writeAll(iso);
                i += 3;
            } else if (sub == 't') {
                try out.print("{d}", .{commit.author_time});
                i += 3;
            } else {
                return error.UnsupportedFormat;
            }
        } else if (next == 'c' and i + 2 < spec.len and spec[i + 2] == 't') {
            try out.print("{d}", .{commit.timestamp});
            i += 3;
        } else if (next == 'x' and i + 3 < spec.len) {
            const byte = std.fmt.parseInt(u8, spec[i + 2 .. i + 4], 16) catch return error.UnsupportedFormat;
            try out.writeByte(byte);
            i += 4;
        } else {
            return error.UnsupportedFormat;
        }
    }
    try out.writeByte(if (nul_terminated) 0 else '\n');
}

fn writeCommitSubject(out: *std.Io.Writer, data: []const u8) !void {
    const message = try extractCommitMessage(data);
    const end_subject = std.mem.find(u8, message, "\n\n") orelse message.len;
    const subject = std.mem.trim(u8, message[0..end_subject], "\r\n");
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
    const message = try extractCommitMessage(data);
    try out.writeAll(message);
    try out.writeByte('\n');
}

pub fn log(repo: Repo, args: []const []const u8, quote_path: bool, out: *std.Io.Writer) !void {
    var expression: []const u8 = "";
    var format: LogFormat = .moonraker;
    var custom_format: []const u8 = "";
    var format_explicit = false;
    var oneline = false;
    var diff_flags: diff.LogDiffFlags = .{ .quote_path = quote_path };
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
        if (arg.len == 0) return error.InvalidArguments;
        if (arg[0] != '-') {
            expression = arg;
        } else if (std.mem.eql(u8, arg, "--oneline")) {
            oneline = true;
        } else if (std.mem.eql(u8, arg, "--stat")) {
            diff_flags.stat = true;
        } else if (std.mem.eql(u8, arg, "--name-only")) {
            diff_flags.name_only = true;
        } else if (std.mem.eql(u8, arg, "--name-status")) {
            diff_flags.name_status = true;
        } else if (std.mem.eql(u8, arg, "--raw")) {
            diff_flags.raw = true;
        } else if (std.mem.eql(u8, arg, "--numstat")) {
            diff_flags.numstat = true;
        } else if (std.mem.eql(u8, arg, "-z")) {
            diff_flags.nul_terminated = true;
        } else if (std.mem.eql(u8, arg, "-M")) {
            diff_flags.detect_renames = true;
        } else if (std.mem.eql(u8, arg, "--diff-merges=first-parent")) {
            diff_flags.diff_merges_first_parent = true;
        } else if (std.mem.eql(u8, arg, "--no-color") or
            std.mem.eql(u8, arg, "--root") or
            std.mem.eql(u8, arg, "--no-show-signature") or
            std.mem.eql(u8, arg, "--no-relative"))
        {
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
                format = .custom;
                custom_format = spec;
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
    const summary_mode = oneline or diff_flags.any();
    if (summary_mode and !format_explicit) format = .oneline;
    const allow_single_rev = summary_mode or format != .moonraker or since_time != null or has_limit;
    if (allow_single_rev and !has_limit) limit = graph.max_commits;
    if (allow_single_rev and expression.len == 0) expression = "HEAD";
    const pathspecs = try diff.Pathspecs.parse(pathspec_args);

    var base_peeled_oid: ?objects.Oid = null;
    var base_header: graph.CommitHeader = undefined;

    var tip_spec: []const u8 = expression;
    if (std.mem.find(u8, expression, "..")) |dots| {
        const base_spec = if (dots == 0) "HEAD" else expression[0..dots];
        tip_spec = if (dots + 2 >= expression.len) "HEAD" else expression[dots + 2 ..];
        const base_raw = try graph.resolveRev(repo, base_spec);
        base_peeled_oid = try graph.peelCommitHeader(repo, base_raw, &base_header);
    } else if (!allow_single_rev) {
        return error.InvalidArguments;
    }

    const tip_raw = try graph.resolveRev(repo, tip_spec);
    var tip_header: graph.CommitHeader = undefined;
    const tip_oid = try graph.peelCommitHeader(repo, tip_raw, &tip_header);

    if (limit == 0) return;
    if (base_peeled_oid) |b_oid| {
        if (std.mem.eql(u8, &b_oid, &tip_oid)) return;
    }

    var tree_cache: diff.TreeByteCache = .init;
    defer tree_cache.deinit(repo.allocator);
    const active_tree_cache: ?*diff.TreeByteCache = if (diff_flags.any() or pathspecs.len > 0) &tree_cache else null;

    if (repo.cg) |cg| {
        if (try cg.lookupIndex(repo.allocator, repo.io, repo.common, tip_oid)) |tip_cg_idx| {
            const base_cg_idx: ?u32 = if (base_peeled_oid) |b_oid|
                try cg.lookupIndex(repo.allocator, repo.io, repo.common, b_oid)
            else
                null;
            if (base_peeled_oid == null or base_cg_idx != null) {
                return logFast(
                    repo,
                    cg,
                    tip_cg_idx,
                    base_cg_idx,
                    limit,
                    since_time,
                    format,
                    custom_format,
                    diff_flags,
                    &pathspecs,
                    active_tree_cache,
                    out,
                );
            }
        }
    }

    var oid_to_idx: std.AutoHashMapUnmanaged(objects.Oid, u32) = .empty;
    defer oid_to_idx.deinit(repo.allocator);
    var nodes: std.ArrayList(LogNode) = .empty;
    defer nodes.deinit(repo.allocator);
    var edges: std.ArrayList(objects.Oid) = .empty;
    defer edges.deinit(repo.allocator);
    var heap: std.ArrayList(LogHeapItem) = .empty;
    defer heap.deinit(repo.allocator);

    var header: graph.CommitHeader = undefined;

    if (base_peeled_oid) |b_oid| {
        const base_parent_start = edges.items.len;
        try edges.appendSlice(repo.allocator, base_header.parents[0..base_header.parent_count]);
        const base_parent_count = std.math.cast(u8, base_header.parent_count) orelse return error.TooManyParents;
        try nodes.append(repo.allocator, .{
            .oid = b_oid,
            .time = base_header.committer_time,
            .parent_start = base_parent_start,
            .parent_count = base_parent_count,
            .color = .excluded,
            .in_heap = false,
            .pushed_excluded = true,
            .expanded_excluded = false,
        });
        try oid_to_idx.put(repo.allocator, b_oid, 0);
        try logHeapPush(repo.allocator, &heap, .{ .idx = 0, .time = base_header.committer_time, .excluded = true });
    }

    const tip_parent_start = edges.items.len;
    try edges.appendSlice(repo.allocator, tip_header.parents[0..tip_header.parent_count]);
    const tip_parent_count = std.math.cast(u8, tip_header.parent_count) orelse return error.TooManyParents;
    const tip_idx = std.math.cast(u32, nodes.items.len) orelse return error.TooManyCommits;
    try nodes.append(repo.allocator, .{
        .oid = tip_oid,
        .time = tip_header.committer_time,
        .parent_start = tip_parent_start,
        .parent_count = tip_parent_count,
        .color = .included,
        .in_heap = true,
        .pushed_excluded = false,
        .expanded_excluded = false,
    });
    try oid_to_idx.put(repo.allocator, tip_oid, tip_idx);
    try logHeapPush(repo.allocator, &heap, .{ .idx = tip_idx, .time = tip_header.committer_time, .excluded = false });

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
                    try graph.loadCommitHeader(repo, parent_oid, &header);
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
                        .color = .excluded,
                        .in_heap = false,
                        .pushed_excluded = true,
                        .expanded_excluded = false,
                    });
                    oid_to_idx.putAssumeCapacity(parent_oid, new_idx);
                    heap.appendAssumeCapacity(.{
                        .idx = new_idx,
                        .time = header.committer_time,
                        .excluded = true,
                    });
                    logHeapSiftUp(heap.items);
                }
            }
        } else {
            nodes.items[idx].in_heap = false;
            if (nodes.items[idx].color == .excluded) continue;
            included_in_heap -= 1;
            const time_ok = if (since_time) |since| nodes.items[idx].time >= since else true;
            const should_emit = time_ok and (if (pathspecs.len == 0)
                true
            else
                try diff.commitTouchesPathspecsCached(repo, nodes.items[idx].oid, &pathspecs, active_tree_cache));
            if (should_emit) {
                try emitLogCommit(repo, nodes.items[idx].oid, format, custom_format, diff_flags, &pathspecs, active_tree_cache, out);
                emitted += 1;
                if (emitted >= limit) return;
            }
            const p_start = nodes.items[idx].parent_start;
            const p_count: usize = nodes.items[idx].parent_count;
            for (0..p_count) |p_i| {
                const parent_oid = edges.items[p_start + p_i];
                if (oid_to_idx.contains(parent_oid)) continue;
                if (nodes.items.len >= graph.max_commits) return error.TooManyCommits;
                try graph.loadCommitHeader(repo, parent_oid, &header);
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

const FastLogNode = struct {
    cg_idx: u32,
    time: i64,
    parent_start: u32,
    parent_count: u8,
    color: LogColor,
    in_heap: bool,
    pushed_excluded: bool,
    expanded_excluded: bool,
};

fn emitLogCommit(
    repo: Repo,
    oid: objects.Oid,
    format: anytype,
    custom_format: []const u8,
    diff_flags: diff.LogDiffFlags,
    pathspecs: *const diff.Pathspecs,
    tree_cache: ?*diff.TreeByteCache,
    out: *std.Io.Writer,
) !void {
    if ((format == .oneline or format == .subject) and !diff_flags.any()) {
        var prefix_buf: [512]u8 = undefined;
        if (try repo.objectPrefix(oid, &prefix_buf)) |p| {
            if (p.kind == .commit) {
                const slice = prefix_buf[0..p.len];
                if (findDoubleNewline(slice)) |split| {
                    const body_start = split + 2;
                    if (p.complete or std.mem.findScalarPos(u8, slice, body_start, '\n') != null) {
                        if (format == .oneline) {
                            try writeCommitOneline(out, oid, slice);
                        } else {
                            try writeCommitSubject(out, slice);
                        }
                        return;
                    }
                } else if (p.complete) {
                    if (format == .oneline) {
                        try writeCommitOneline(out, oid, slice);
                    } else {
                        try writeCommitSubject(out, slice);
                    }
                    return;
                }
            }
        }
    }
    const object = try repo.object(oid);
    defer repo.allocator.free(object.data);
    if (object.kind != .commit) return error.NotCommit;
    switch (format) {
        .moonraker => try writeCommitLog(out, oid, object.data),
        .oneline => {
            try writeCommitOneline(out, oid, object.data);
            if (diff_flags.any()) {
                _ = try diff.writeCommitDiffFromDataCached(repo, oid, object.data, diff_flags, pathspecs, tree_cache, out);
            }
        },
        .subject => {
            try writeCommitSubject(out, object.data);
            if (diff_flags.any()) {
                _ = try diff.writeCommitDiffFromDataCached(repo, oid, object.data, diff_flags, pathspecs, tree_cache, out);
            }
        },
        .raw_body => {
            try writeCommitRawBody(out, object.data);
            if (diff_flags.any()) {
                _ = try diff.writeCommitDiffFromDataCached(repo, oid, object.data, diff_flags, pathspecs, tree_cache, out);
            }
        },
        .custom => {
            try writeCommitCustomFormat(out, oid, object.data, custom_format, diff_flags.nul_terminated);
            if (diff_flags.any()) {
                _ = try diff.writeCommitDiffFromDataCached(repo, oid, object.data, diff_flags, pathspecs, tree_cache, out);
            }
        },
    }
}

fn emitLogRangeMain(
    repo: Repo,
    oids: []const objects.Oid,
    format: LogFormat,
    custom_format: []const u8,
    diff_flags: diff.LogDiffFlags,
    pathspecs: *const diff.Pathspecs,
    tree_cache: ?*diff.TreeByteCache,
    out: *std.Io.Writer,
) !void {
    for (oids) |oid| {
        try emitLogCommit(repo, oid, format, custom_format, diff_flags, pathspecs, tree_cache, out);
    }
}

fn emitLogRangeBg(
    repo: Repo,
    oids: []const objects.Oid,
    format: LogFormat,
    custom_format: []const u8,
    diff_flags: diff.LogDiffFlags,
    pathspecs: *const diff.Pathspecs,
    bg_out: *std.Io.Writer.Allocating,
) !void {
    var worker_packs: pack.Cache = .init;
    defer worker_packs.deinit(repo.allocator, repo.io);
    worker_packs.pack_subpath = repo.packs.pack_subpath;
    const worker_repo: Repo = .{
        .allocator = repo.allocator,
        .io = repo.io,
        .dir = repo.dir,
        .git = repo.git,
        .common = repo.common,
        .packs = &worker_packs,
        .cg = null,
        .shallow = repo.shallow,
        .index_file = repo.index_file,
        .is_bare = repo.is_bare,
        .objects_dir = repo.objects_dir,
        .alt_objects = repo.alt_objects,
    };
    var worker_tree_cache: diff.TreeByteCache = .{};
    defer worker_tree_cache.deinit(repo.allocator);
    const active_cache: ?*diff.TreeByteCache = if (diff_flags.any()) &worker_tree_cache else null;
    for (oids) |oid| {
        try emitLogCommit(worker_repo, oid, format, custom_format, diff_flags, pathspecs, active_cache, &bg_out.writer);
    }
}

fn logFast(
    repo: Repo,
    cg: *commit_graph.Chain,
    tip_cg_idx: u32,
    base_cg_idx: ?u32,
    limit: usize,
    since_time: ?i64,
    format: LogFormat,
    custom_format: []const u8,
    diff_flags: diff.LogDiffFlags,
    pathspecs: *const diff.Pathspecs,
    tree_cache: ?*diff.TreeByteCache,
    out: *std.Io.Writer,
) !void {
    var cg_to_node: graph.FastU32Map = .empty;
    defer cg_to_node.deinit(repo.allocator);
    var nodes: std.ArrayList(FastLogNode) = .empty;
    defer nodes.deinit(repo.allocator);
    var edges: std.ArrayList(u32) = .empty;
    defer edges.deinit(repo.allocator);
    var heap: std.ArrayList(LogHeapItem) = .empty;
    defer heap.deinit(repo.allocator);
    const batch_parallel = pathspecs.len == 0 and limit >= 16;
    var collected_oids: std.ArrayList(objects.Oid) = .empty;
    defer collected_oids.deinit(repo.allocator);

    var fc: commit_graph.FastCommit = undefined;

    if (base_cg_idx) |b_idx| {
        if (!try cg.loadFastInto(repo.io, b_idx, &fc)) return error.InvalidObject;
        const p_start = std.math.cast(u32, edges.items.len) orelse return error.TooManyCommits;
        try edges.appendSlice(repo.allocator, fc.parents[0..fc.parent_count]);
        const p_count = std.math.cast(u8, fc.parent_count) orelse return error.TooManyParents;
        try nodes.append(repo.allocator, .{
            .cg_idx = b_idx,
            .time = fc.committer_time,
            .parent_start = p_start,
            .parent_count = p_count,
            .color = .excluded,
            .in_heap = false,
            .pushed_excluded = true,
            .expanded_excluded = false,
        });
        try cg_to_node.put(repo.allocator, b_idx, 0);
        try logHeapPush(repo.allocator, &heap, .{ .idx = 0, .time = fc.committer_time, .excluded = true });
    }

    if (!try cg.loadFastInto(repo.io, tip_cg_idx, &fc)) return error.InvalidObject;
    const tip_p_start = std.math.cast(u32, edges.items.len) orelse return error.TooManyCommits;
    try edges.appendSlice(repo.allocator, fc.parents[0..fc.parent_count]);
    const tip_p_count = std.math.cast(u8, fc.parent_count) orelse return error.TooManyParents;
    const tip_node_idx = std.math.cast(u32, nodes.items.len) orelse return error.TooManyCommits;
    try nodes.append(repo.allocator, .{
        .cg_idx = tip_cg_idx,
        .time = fc.committer_time,
        .parent_start = tip_p_start,
        .parent_count = tip_p_count,
        .color = .included,
        .in_heap = true,
        .pushed_excluded = false,
        .expanded_excluded = false,
    });
    try cg_to_node.put(repo.allocator, tip_cg_idx, tip_node_idx);
    try logHeapPush(repo.allocator, &heap, .{ .idx = tip_node_idx, .time = fc.committer_time, .excluded = false });

    var included_in_heap: usize = 1;
    var emitted: usize = 0;
    const max_pops = graph.max_commits * 2;
    var walk_done = false;
    for (0..max_pops) |_| {
        if (included_in_heap == 0 or emitted >= limit) {
            walk_done = true;
            break;
        }
        const item = logHeapPop(&heap) orelse {
            walk_done = true;
            break;
        };
        const idx = item.idx;
        if (item.excluded) {
            if (nodes.items[idx].expanded_excluded) continue;
            nodes.items[idx].expanded_excluded = true;
            const p_start: usize = nodes.items[idx].parent_start;
            const p_count: usize = nodes.items[idx].parent_count;
            for (0..p_count) |p_i| {
                const parent_cg = edges.items[p_start + p_i];
                if (cg_to_node.get(parent_cg)) |p_idx| {
                    if (nodes.items[p_idx].color == .included) {
                        nodes.items[p_idx].color = .excluded;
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
                    if (!try cg.loadFastInto(repo.io, parent_cg, &fc)) return error.InvalidObject;
                    const new_idx = std.math.cast(u32, nodes.items.len) orelse return error.TooManyCommits;
                    const new_p_start = std.math.cast(u32, edges.items.len) orelse return error.TooManyCommits;
                    try edges.appendSlice(repo.allocator, fc.parents[0..fc.parent_count]);
                    const new_p_count = std.math.cast(u8, fc.parent_count) orelse return error.TooManyParents;
                    try nodes.ensureUnusedCapacity(repo.allocator, 1);
                    try heap.ensureUnusedCapacity(repo.allocator, 1);
                    try cg_to_node.put(repo.allocator, parent_cg, new_idx);
                    nodes.appendAssumeCapacity(.{
                        .cg_idx = parent_cg,
                        .time = fc.committer_time,
                        .parent_start = new_p_start,
                        .parent_count = new_p_count,
                        .color = .excluded,
                        .in_heap = false,
                        .pushed_excluded = true,
                        .expanded_excluded = false,
                    });
                    heap.appendAssumeCapacity(.{
                        .idx = new_idx,
                        .time = fc.committer_time,
                        .excluded = true,
                    });
                    logHeapSiftUp(heap.items);
                }
            }
        } else {
            nodes.items[idx].in_heap = false;
            if (nodes.items[idx].color == .excluded) continue;
            included_in_heap -= 1;
            const time_ok = if (since_time) |since| nodes.items[idx].time >= since else true;
            const p_start: usize = nodes.items[idx].parent_start;
            const p_count: usize = nodes.items[idx].parent_count;
            var treesame_parent: ?u32 = null;
            if (time_ok) {
                if (batch_parallel) {
                    const oid = (try cg.oidAt(repo.io, nodes.items[idx].cg_idx)) orelse return error.InvalidObject;
                    try collected_oids.append(repo.allocator, oid);
                    emitted += 1;
                    if (emitted >= limit) {
                        walk_done = true;
                        break;
                    }
                } else {
                    const should_emit = if (pathspecs.len == 0)
                        true
                    else blk: {
                        const commit_tree = (try cg.treeOidAt(repo.io, nodes.items[idx].cg_idx)) orelse return error.InvalidObject;
                        if (p_count > 1) {
                            // Git default history simplification: if a merge is TREESAME to any parent
                            // on the pathspecs, skip emitting the merge and follow only that parent.
                            for (0..p_count) |p_i| {
                                const p_cg = edges.items[p_start + p_i];
                                const p_tree = (try cg.treeOidAt(repo.io, p_cg)) orelse return error.InvalidObject;
                                if (!try diff.treesTouchPathspecsCached(repo, p_tree, commit_tree, pathspecs, tree_cache)) {
                                    treesame_parent = p_cg;
                                    break;
                                }
                            }
                            break :blk treesame_parent == null;
                        }
                        const parent_tree: ?objects.Oid = if (p_count > 0)
                            (try cg.treeOidAt(repo.io, edges.items[p_start])) orelse return error.InvalidObject
                        else
                            null;
                        break :blk try diff.treesTouchPathspecsCached(repo, parent_tree, commit_tree, pathspecs, tree_cache);
                    };
                    if (should_emit) {
                        const oid = (try cg.oidAt(repo.io, nodes.items[idx].cg_idx)) orelse return error.InvalidObject;
                        try emitLogCommit(repo, oid, format, custom_format, diff_flags, pathspecs, tree_cache, out);
                        emitted += 1;
                        if (emitted >= limit) return;
                    }
                }
            }
            for (0..p_count) |p_i| {
                const parent_cg = edges.items[p_start + p_i];
                if (treesame_parent) |ts_p| {
                    if (parent_cg != ts_p) continue;
                }
                if (cg_to_node.get(parent_cg) != null) continue;
                if (nodes.items.len >= graph.max_commits) return error.TooManyCommits;
                if (!try cg.loadFastInto(repo.io, parent_cg, &fc)) return error.InvalidObject;
                const new_idx = std.math.cast(u32, nodes.items.len) orelse return error.TooManyCommits;
                const new_p_start = std.math.cast(u32, edges.items.len) orelse return error.TooManyCommits;
                try edges.appendSlice(repo.allocator, fc.parents[0..fc.parent_count]);
                const new_p_count = std.math.cast(u8, fc.parent_count) orelse return error.TooManyParents;
                try nodes.ensureUnusedCapacity(repo.allocator, 1);
                try heap.ensureUnusedCapacity(repo.allocator, 1);
                try cg_to_node.put(repo.allocator, parent_cg, new_idx);
                nodes.appendAssumeCapacity(.{
                    .cg_idx = parent_cg,
                    .time = fc.committer_time,
                    .parent_start = new_p_start,
                    .parent_count = new_p_count,
                    .color = .included,
                    .in_heap = true,
                    .pushed_excluded = false,
                    .expanded_excluded = false,
                });
                heap.appendAssumeCapacity(.{
                    .idx = new_idx,
                    .time = fc.committer_time,
                    .excluded = false,
                });
                logHeapSiftUp(heap.items);
                included_in_heap += 1;
            }
        }
    }
    if (!walk_done) return error.TooManyCommits;
    if (batch_parallel) {
        const oids = collected_oids.items;
        if (oids.len >= 16) {
            const mid = oids.len / 2;
            var bg_out: std.Io.Writer.Allocating = .init(repo.allocator);
            defer bg_out.deinit();
            var bg = repo.io.async(emitLogRangeBg, .{
                repo,
                oids[mid..],
                format,
                custom_format,
                diff_flags,
                pathspecs,
                &bg_out,
            });
            const main_res = emitLogRangeMain(repo, oids[0..mid], format, custom_format, diff_flags, pathspecs, tree_cache, out);
            const bg_res = bg.await(repo.io);
            try main_res;
            try bg_res;
            try out.writeAll(bg_out.written());
        } else {
            try emitLogRangeMain(repo, oids, format, custom_format, diff_flags, pathspecs, tree_cache, out);
        }
    }
}

fn shortRefName(name: []const u8) []const u8 {
    if (std.mem.startsWith(u8, name, "refs/heads/")) return name["refs/heads/".len..];
    if (std.mem.startsWith(u8, name, "refs/remotes/")) return name["refs/remotes/".len..];
    if (std.mem.startsWith(u8, name, "refs/tags/")) return name["refs/tags/".len..];
    return name;
}

fn stripRefComponents(name: []const u8, count: usize) []const u8 {
    var rest = name;
    var stripped: usize = 0;
    while (stripped < count) : (stripped += 1) {
        const slash = std.mem.findScalar(u8, rest, '/') orelse return rest;
        rest = rest[slash + 1 ..];
    }
    return rest;
}

const UpstreamInfo = struct {
    full_ref: ?[]const u8 = null,
    remote_ref: ?[]const u8 = null,
    remote_name: ?[]const u8 = null,
};

fn resolveBranchUpstream(
    cfg: []const u8,
    ref_name: []const u8,
    out_buf: *[4096]u8,
) UpstreamInfo {
    if (!std.mem.startsWith(u8, ref_name, "refs/heads/")) return .{};
    const branch = ref_name["refs/heads/".len..];
    var sec_buf: [512]u8 = undefined;
    const section = std.mem.print(&sec_buf, "branch \"{s}\"", .{branch}) catch return .{};
    const remote = config.value(cfg, section, "remote") orelse return .{};
    const merge_ref = config.value(cfg, section, "merge") orelse return .{};
    if (std.mem.eql(u8, remote, ".")) {
        return .{ .full_ref = merge_ref, .remote_ref = merge_ref, .remote_name = remote };
    }
    const short_merge = if (std.mem.startsWith(u8, merge_ref, "refs/heads/"))
        merge_ref["refs/heads/".len..]
    else
        merge_ref;
    const full = std.mem.print(out_buf, "refs/remotes/{s}/{s}", .{ remote, short_merge }) catch return .{};
    return .{ .full_ref = full, .remote_ref = merge_ref, .remote_name = remote };
}

fn resolveBranchPush(
    cfg: []const u8,
    ref_name: []const u8,
    upstream: UpstreamInfo,
    out_buf: *[4096]u8,
) struct { remote_name: ?[]const u8 = null, full_ref: ?[]const u8 = null } {
    if (!std.mem.startsWith(u8, ref_name, "refs/heads/")) return .{};
    const branch = ref_name["refs/heads/".len..];
    var sec_buf: [512]u8 = undefined;
    const section = std.mem.print(&sec_buf, "branch \"{s}\"", .{branch}) catch return .{};
    const push_remote = config.value(cfg, section, "pushRemote") orelse
        config.value(cfg, "remote", "pushDefault") orelse
        upstream.remote_name orelse
        return .{};
    if (std.mem.eql(u8, push_remote, ".")) {
        return .{ .remote_name = push_remote, .full_ref = upstream.full_ref };
    }
    const push_default = config.value(cfg, "push", "default") orelse "simple";
    if ((std.mem.eql(u8, push_default, "upstream") or std.mem.eql(u8, push_default, "tracking")) and
        (if (upstream.remote_name) |rn| std.mem.eql(u8, rn, push_remote) else false))
    {
        return .{ .remote_name = push_remote, .full_ref = upstream.full_ref };
    }
    const full = std.mem.print(out_buf, "refs/remotes/{s}/{s}", .{ push_remote, branch }) catch return .{};
    return .{ .remote_name = push_remote, .full_ref = full };
}

fn refCommitterTime(repo: Repo, ref: Repo.RefDetail) !?i64 {
    if (ref.peeled_oid != null) return null;
    if (try repo.commitGraphLookup(ref.oid)) |meta| {
        return meta.committer_time;
    }
    const kind = repo.objectType(ref.oid) catch |err| switch (err) {
        error.UnknownObject, error.InvalidObject => return null,
        else => return err,
    };
    if (kind != .commit) return null;
    var hdr: graph.CommitHeader = undefined;
    graph.loadCommitHeader(repo, ref.oid, &hdr) catch |err| switch (err) {
        error.NotCommit, error.UnknownObject, error.InvalidObject => return null,
        else => return err,
    };
    return hdr.committer_time;
}

fn refCreatorTime(repo: Repo, ref: Repo.RefDetail) !?i64 {
    if (ref.peeled_oid != null) {
        var prefix_buf: [256]u8 = undefined;
        if (try repo.objectPrefix(ref.oid, &prefix_buf)) |p| {
            if (p.kind == .tag) {
                const slice = prefix_buf[0..p.len];
                if (tagTimestamp(slice)) |ts| {
                    return ts;
                } else |_| {
                    if (p.complete) return 0;
                }
            } else {
                return null;
            }
        }
        const obj = repo.object(ref.oid) catch |err| switch (err) {
            error.UnknownObject, error.InvalidObject => return null,
            else => return err,
        };
        defer repo.allocator.free(obj.data);
        if (obj.kind == .tag) {
            return tagTimestamp(obj.data) catch 0;
        }
        return null;
    }
    if (try repo.commitGraphLookup(ref.oid)) |meta| {
        return meta.committer_time;
    }
    var prefix_buf: [256]u8 = undefined;
    if (try repo.objectPrefix(ref.oid, &prefix_buf)) |p| {
        if (p.kind == .tag) {
            const slice = prefix_buf[0..p.len];
            if (tagTimestamp(slice)) |ts| {
                return ts;
            } else |_| {
                if (p.complete) return 0;
            }
        } else if (p.kind == .tree or p.kind == .blob) {
            return null;
        }
    }
    const obj = repo.object(ref.oid) catch |err| switch (err) {
        error.UnknownObject, error.InvalidObject => return null,
        else => return err,
    };
    defer repo.allocator.free(obj.data);
    return switch (obj.kind) {
        .tag => tagTimestamp(obj.data) catch 0,
        .commit => blk: {
            var hdr: graph.CommitHeader = undefined;
            graph.parseCommitHeader(obj.data, &hdr) catch break :blk null;
            break :blk hdr.committer_time;
        },
        .tree, .blob => null,
    };
}

fn formatRefAtom(
    repo: Repo,
    cfg: []const u8,
    ref: Repo.RefDetail,
    has_cached_time: bool,
    committer_time: ?i64,
    upstream_cached: *?UpstreamInfo,
    up_buf: *[4096]u8,
    atom: []const u8,
    out: *std.Io.Writer,
) !void {
    if (std.mem.eql(u8, atom, "refname")) {
        try out.writeAll(ref.name);
    } else if (std.mem.eql(u8, atom, "refname:short")) {
        try out.writeAll(shortRefName(ref.name));
    } else if (std.mem.startsWith(u8, atom, "refname:strip=")) {
        const n = std.fmt.parseInt(usize, atom["refname:strip=".len..], 10) catch return error.UnsupportedFormat;
        try out.writeAll(stripRefComponents(ref.name, n));
    } else if (std.mem.eql(u8, atom, "objectname")) {
        try out.writeAll(&objects.formatOid(ref.oid));
    } else if (std.mem.eql(u8, atom, "objecttype")) {
        const kind = if (ref.peeled_oid != null) objects.Kind.tag else try repo.objectType(ref.oid);
        try out.writeAll(@tagName(kind));
    } else if (std.mem.eql(u8, atom, "symref")) {
        if (ref.symref) |s| try out.writeAll(s);
    } else if (std.mem.eql(u8, atom, "upstream")) {
        const up = upstream_cached.* orelse blk: {
            const resolved = resolveBranchUpstream(cfg, ref.name, up_buf);
            upstream_cached.* = resolved;
            break :blk resolved;
        };
        if (up.full_ref) |u| try out.writeAll(u);
    } else if (std.mem.eql(u8, atom, "upstream:short")) {
        const up = upstream_cached.* orelse blk: {
            const resolved = resolveBranchUpstream(cfg, ref.name, up_buf);
            upstream_cached.* = resolved;
            break :blk resolved;
        };
        if (up.full_ref) |u| try out.writeAll(shortRefName(u));
    } else if (std.mem.eql(u8, atom, "upstream:remoteref")) {
        const up = upstream_cached.* orelse blk: {
            const resolved = resolveBranchUpstream(cfg, ref.name, up_buf);
            upstream_cached.* = resolved;
            break :blk resolved;
        };
        if (up.remote_ref) |r| try out.writeAll(r);
    } else if (std.mem.eql(u8, atom, "upstream:track,nobracket")) {
        const up = upstream_cached.* orelse blk: {
            const resolved = resolveBranchUpstream(cfg, ref.name, up_buf);
            upstream_cached.* = resolved;
            break :blk resolved;
        };
        if (up.full_ref) |u| {
            const up_oid: ?objects.Oid = repo.resolveExactRef(u) catch |err| switch (err) {
                error.UnknownRef, error.InvalidRef => null,
                else => return err,
            };
            if (up_oid) |target_oid| {
                const ab = try graph.aheadBehind(repo, ref.oid, target_oid);
                if (ab.ahead > 0 and ab.behind > 0) {
                    try out.print("ahead {d}, behind {d}", .{ ab.ahead, ab.behind });
                } else if (ab.ahead > 0) {
                    try out.print("ahead {d}", .{ab.ahead});
                } else if (ab.behind > 0) {
                    try out.print("behind {d}", .{ab.behind});
                }
            } else {
                try out.writeAll("gone");
            }
        }
    } else if (std.mem.eql(u8, atom, "push")) {
        const up = upstream_cached.* orelse blk: {
            const resolved = resolveBranchUpstream(cfg, ref.name, up_buf);
            upstream_cached.* = resolved;
            break :blk resolved;
        };
        var push_buf: [4096]u8 = undefined;
        const p = resolveBranchPush(cfg, ref.name, up, &push_buf);
        if (p.full_ref) |pf| try out.writeAll(pf);
    } else if (std.mem.eql(u8, atom, "push:remotename")) {
        const up = upstream_cached.* orelse blk: {
            const resolved = resolveBranchUpstream(cfg, ref.name, up_buf);
            upstream_cached.* = resolved;
            break :blk resolved;
        };
        var push_buf: [4096]u8 = undefined;
        const p = resolveBranchPush(cfg, ref.name, up, &push_buf);
        if (p.remote_name) |rn| try out.writeAll(rn);
    } else if (std.mem.eql(u8, atom, "worktreepath")) {
        if (try worktrees.branchWorktreePath(repo, ref.name)) |wt_path| {
            defer repo.allocator.free(wt_path);
            try out.writeAll(wt_path);
        }
    } else if (std.mem.eql(u8, atom, "committerdate:unix")) {
        const ts_opt = if (has_cached_time) committer_time else try refCommitterTime(repo, ref);
        if (ts_opt) |ts| try out.print("{d}", .{ts});
    } else {
        return error.UnsupportedFormat;
    }
}

fn writeFormattedRef(
    repo: Repo,
    cfg: []const u8,
    ref: Repo.RefDetail,
    has_cached_time: bool,
    committer_time: ?i64,
    format: []const u8,
    out: *std.Io.Writer,
) !void {
    var upstream_cached: ?UpstreamInfo = null;
    var up_buf: [4096]u8 = undefined;
    var i: usize = 0;
    while (i < format.len) {
        if (format[i] != '%') {
            try out.writeByte(format[i]);
            i += 1;
            continue;
        }
        if (i + 1 >= format.len) {
            try out.writeByte('%');
            break;
        }
        const next = format[i + 1];
        if (next == '%') {
            try out.writeByte('%');
            i += 2;
        } else if (next == '(') {
            const close = std.mem.findScalarPos(u8, format, i + 2, ')') orelse return error.UnsupportedFormat;
            const atom = format[i + 2 .. close];
            try formatRefAtom(repo, cfg, ref, has_cached_time, committer_time, &upstream_cached, &up_buf, atom, out);
            i = close + 1;
        } else if (i + 2 < format.len and std.ascii.isHex(format[i + 1]) and std.ascii.isHex(format[i + 2])) {
            const byte = std.fmt.parseInt(u8, format[i + 1 .. i + 3], 16) catch return error.UnsupportedFormat;
            try out.writeByte(byte);
            i += 3;
        } else {
            try out.writeByte('%');
            i += 1;
        }
    }
    try out.writeByte('\n');
}

pub fn tags(repo: Repo, args: []const []const u8, out: *std.Io.Writer) !void {
    var count: usize = 0;
    var has_count = false;
    var contains: ?[]const u8 = null;
    var merged: ?[]const u8 = null;
    var format_spec: ?[]const u8 = null;
    var sort_mode: enum { name, creatordate_desc, committerdate_desc } = .name;
    var prefixes: [32][]const u8 = @splat("");
    var prefix_count: usize = 0;

    for (args) |arg| {
        if (std.mem.startsWith(u8, arg, "--count=")) {
            count = try std.fmt.parseInt(usize, arg[8..], 10);
            has_count = true;
        } else if (std.mem.startsWith(u8, arg, "--contains=")) {
            contains = arg[11..];
        } else if (std.mem.startsWith(u8, arg, "--merged=")) {
            merged = arg[9..];
        } else if (std.mem.startsWith(u8, arg, "--format=")) {
            format_spec = arg[9..];
        } else if (std.mem.startsWith(u8, arg, "--sort=")) {
            const sort_arg = arg[7..];
            if (std.mem.eql(u8, sort_arg, "-creatordate")) {
                sort_mode = .creatordate_desc;
            } else if (std.mem.eql(u8, sort_arg, "-committerdate")) {
                sort_mode = .committerdate_desc;
            } else {
                return error.UnsupportedSort;
            }
        } else if (arg.len > 0 and arg[0] != '-') {
            if (prefix_count >= prefixes.len) return error.InvalidArguments;
            prefixes[prefix_count] = arg;
            prefix_count += 1;
        } else {
            return error.InvalidArguments;
        }
    }

    const is_moonraker_tag_mode = (if (format_spec) |fs| std.mem.eql(u8, fs, ref_format) else false) or
        contains != null or merged != null;

    if (!is_moonraker_tag_mode) {
        const limit: usize = if (has_count and count != 0) count else Repo.max_refs;
        if (limit > Repo.max_refs) return error.TooManyRefs;
        const spec = format_spec orelse "%(objectname) %(objecttype)%09%(refname)";
        const needs_cfg = std.mem.find(u8, spec, "%(upstream") != null or std.mem.find(u8, spec, "%(push") != null;
        const cfg_bytes: ?[]u8 = if (needs_cfg)
            repo.read("config") catch |err| switch (err) {
                error.FileNotFound => null,
                else => return err,
            }
        else
            null;
        defer if (cfg_bytes) |b| repo.allocator.free(b);
        const cfg = cfg_bytes orelse "";

        const active_prefixes = prefixes[0..prefix_count];
        const ref_details = try repo.refsWithSymrefsFiltered(active_prefixes);
        defer repo.freeRefDetails(ref_details);
        const emit_count = @min(limit, ref_details.len);
        if (sort_mode == .committerdate_desc or sort_mode == .creatordate_desc) {
            const EntryWithTime = struct {
                ref: Repo.RefDetail,
                time: ?i64,
            };
            var filtered = try std.ArrayList(EntryWithTime).initCapacity(repo.allocator, ref_details.len);
            defer filtered.deinit(repo.allocator);
            for (ref_details) |ref| {
                const ts = if (sort_mode == .creatordate_desc)
                    try refCreatorTime(repo, ref)
                else
                    try refCommitterTime(repo, ref);
                filtered.appendAssumeCapacity(.{ .ref = ref, .time = ts });
            }
            std.mem.sort(EntryWithTime, filtered.items, {}, struct {
                fn less(_: void, a: EntryWithTime, b: EntryWithTime) bool {
                    const at = a.time orelse 0;
                    const bt = b.time orelse 0;
                    if (at != bt) return at > bt;
                    return std.mem.order(u8, a.ref.name, b.ref.name) == .lt;
                }
            }.less);
            const has_committer_time = sort_mode == .committerdate_desc;
            for (filtered.items[0..emit_count]) |item| {
                try writeFormattedRef(repo, cfg, item.ref, has_committer_time, if (has_committer_time) item.time else null, spec, out);
            }
        } else {
            var already_sorted = true;
            if (ref_details.len > 1) {
                for (0..ref_details.len - 1) |idx| {
                    if (std.mem.order(u8, ref_details[idx].name, ref_details[idx + 1].name) == .gt) {
                        already_sorted = false;
                        break;
                    }
                }
            }
            if (!already_sorted) {
                std.mem.sort(Repo.RefDetail, ref_details, {}, struct {
                    fn less(_: void, a: Repo.RefDetail, b: Repo.RefDetail) bool {
                        return std.mem.order(u8, a.name, b.name) == .lt;
                    }
                }.less);
            }
            for (ref_details[0..emit_count]) |ref| {
                try writeFormattedRef(repo, cfg, ref, false, null, spec, out);
            }
        }
        return;
    }

    if (prefix_count != 1 or !std.mem.eql(u8, prefixes[0], "refs/tags")) return error.InvalidArguments;
    if (!has_count) count = 100;
    if (count == 0) count = Repo.max_refs;
    if (count > Repo.max_refs) return error.TooManyRefs;
    const start = try graph.peel(repo, try graph.resolveRev(repo, contains orelse "HEAD"));
    const tip = try graph.resolveRev(repo, merged orelse "HEAD");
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
        var pos: usize = 7;
        while (pos + 1 < line.len) {
            const gt = std.mem.findScalarPos(u8, line, pos, '>') orelse return error.InvalidTag;
            if (gt + 1 < line.len and line[gt + 1] == ' ') {
                const tail = line[gt + 2 ..];
                const space = std.mem.findScalar(u8, tail, ' ') orelse return error.InvalidTag;
                return std.fmt.parseInt(i64, tail[0..space], 10);
            }
            pos = gt + 1;
        }
        return error.InvalidTag;
    }
    return 0;
}
