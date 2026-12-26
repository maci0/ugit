// SPDX-License-Identifier: GPL-3.0-only
//! Iterative, bounded commit traversal; no runtime recursion.
const std = @import("std");
const Repo = @import("Repo.zig");
const commit_graph = @import("commit_graph.zig");
const objects = @import("objects.zig");
const Oid = objects.Oid;
pub const max_commits: usize = 4_000_000;
pub const max_parents: usize = 128;

pub const Commit = struct {
    tree: Oid,
    parents: [max_parents]Oid,
    parent_count: usize,
    timestamp: i64,
    author: []const u8,
    author_time: i64 = 0,
    author_tz: []const u8 = "+0000",
    message: []const u8,
};

pub const CommitHeader = struct {
    tree: Oid,
    parents: [max_parents]Oid,
    parent_count: usize,
    committer_time: i64,
    generation: u32 = 0,
};

pub const PeeledObject = struct {
    oid: Oid,
    object: Repo.Object,
};

pub const AheadBehind = struct {
    ahead: usize,
    behind: usize,
};

fn validTimezone(tz: []const u8) bool {
    if (tz.len != 5) return false;
    if (tz[0] != '+' and tz[0] != '-') return false;
    for (tz[1..5]) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    return true;
}

/// Parses only the commit header up to the first blank line without scanning the message body
/// or zeroing unused parent slots. Only `out.parents[0..out.parent_count]` are initialized.
pub fn parseCommitHeader(data: []const u8, out: *CommitHeader) !void {
    out.parent_count = 0;
    out.committer_time = 0;
    out.generation = 0;
    var has_tree = false;
    var has_author = false;
    var has_committer = false;
    var found_separator = false;
    var pos: usize = 0;
    while (pos < data.len) {
        const nl = std.mem.findScalarPos(u8, data, pos, '\n') orelse break;
        const line = data[pos..nl];
        pos = nl + 1;
        if (line.len == 0) {
            found_separator = true;
            break;
        }
        if (std.mem.startsWith(u8, line, "tree ")) {
            out.tree = try objects.parseOid(line[5..]);
            has_tree = true;
        } else if (std.mem.startsWith(u8, line, "parent ")) {
            if (out.parent_count == max_parents) return error.TooManyParents;
            out.parents[out.parent_count] = try objects.parseOid(line[7..]);
            out.parent_count += 1;
        } else if (std.mem.startsWith(u8, line, "author ")) {
            const email = findPair(line, ' ', '<') orelse return error.InvalidCommit;
            if (email < 7) return error.InvalidCommit;
            has_author = true;
        } else if (std.mem.startsWith(u8, line, "committer ")) {
            const end_email = findPair(line, '>', ' ') orelse return error.InvalidCommit;
            const tail = line[end_email + 2 ..];
            const space = std.mem.findScalar(u8, tail, ' ') orelse return error.InvalidCommit;
            out.committer_time = try std.fmt.parseInt(i64, tail[0..space], 10);
            has_committer = true;
        }
    }
    if (!found_separator or !has_tree or !has_author or !has_committer) return error.InvalidCommit;
}

fn findPair(data: []const u8, first: u8, second: u8) ?usize {
    var pos: usize = 0;
    while (pos + 1 < data.len) {
        const hit = std.mem.findScalarPos(u8, data, pos, first) orelse return null;
        if (hit + 1 < data.len and data[hit + 1] == second) return hit;
        pos = hit + 1;
    }
    return null;
}

/// Returned slices borrow data. All wire fields are validated before use.
pub fn parseCommit(data: []const u8) !Commit {
    var result: Commit = .{
        .tree = @splat(0),
        .parents = @splat(@splat(0)),
        .parent_count = 0,
        .timestamp = 0,
        .author = "",
        .author_time = 0,
        .author_tz = "+0000",
        .message = "",
    };
    var has_tree = false;
    var has_author = false;
    var has_committer = false;
    const separator = findPair(data, '\n', '\n') orelse return error.InvalidCommit;
    result.message = data[separator + 2 ..];
    var lines = std.mem.splitScalar(u8, data[0..separator], '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "tree ")) {
            result.tree = try objects.parseOid(line[5..]);
            has_tree = true;
        } else if (std.mem.startsWith(u8, line, "parent ")) {
            if (result.parent_count == max_parents) return error.TooManyParents;
            result.parents[result.parent_count] = try objects.parseOid(line[7..]);
            result.parent_count += 1;
        } else if (std.mem.startsWith(u8, line, "author ")) {
            const email = findPair(line, ' ', '<') orelse return error.InvalidCommit;
            if (email < 7) return error.InvalidCommit;
            result.author = line[7..email];
            const end_email = findPair(line[email..], '>', ' ') orelse return error.InvalidCommit;
            const tail = line[email + end_email + 2 ..];
            const space = std.mem.findScalar(u8, tail, ' ') orelse return error.InvalidCommit;
            result.author_time = try std.fmt.parseInt(i64, tail[0..space], 10);
            const tz = tail[space + 1 ..];
            if (!validTimezone(tz)) return error.InvalidCommit;
            result.author_tz = tz;
            has_author = true;
        } else if (std.mem.startsWith(u8, line, "committer ")) {
            const end_email = findPair(line, '>', ' ') orelse return error.InvalidCommit;
            const tail = line[end_email + 2 ..];
            const space = std.mem.findScalar(u8, tail, ' ') orelse return error.InvalidCommit;
            result.timestamp = try std.fmt.parseInt(i64, tail[0..space], 10);
            has_committer = true;
        }
    }
    if (!has_tree or !has_author or !has_committer) return error.InvalidCommit;
    return result;
}

/// `parseCommitHeader` for the commit `oid`, without the parents that a shallow repository lacks.
pub fn parseHeaderOf(repo: Repo, oid: Oid, data: []const u8, out: *CommitHeader) !void {
    try parseCommitHeader(data, out);
    if (repo.isShallow(oid)) out.parent_count = 0;
}

/// `parseCommit` for the commit `oid`, without the parents that a shallow repository lacks.
pub fn parseCommitOf(repo: Repo, oid: Oid, data: []const u8) !Commit {
    var result = try parseCommit(data);
    if (repo.isShallow(oid)) result.parent_count = 0;
    return result;
}

/// Peels tags to the target commit and returns both the commit OID and its loaded object.
/// Caller frees `result.object.data` with `repo.allocator`.
pub fn peelObject(repo: Repo, start: Oid) !PeeledObject {
    var oid = start;
    for (0..16) |_| {
        const object = try repo.object(oid);
        switch (object.kind) {
            .commit => return .{ .oid = oid, .object = object },
            .tag => {
                defer repo.allocator.free(object.data);
                if (!std.mem.startsWith(u8, object.data, "object ") or object.data.len < 48 or object.data[47] != '\n') return error.InvalidTag;
                oid = try objects.parseOid(object.data[7..47]);
            },
            .blob, .tree => {
                repo.allocator.free(object.data);
                return error.NotCommit;
            },
        }
    }
    return error.TagChainTooDeep;
}

pub fn peel(repo: Repo, start: Oid) !Oid {
    if (try repo.commitGraphLookup(start)) |_| return start;
    const peeled = try peelObject(repo, start);
    repo.allocator.free(peeled.object.data);
    return peeled.oid;
}

/// Loads commit metadata from the commit-graph when available, falling back to
/// reading and parsing the commit object.
pub fn loadCommitHeader(repo: Repo, oid: Oid, out: *CommitHeader) !void {
    if (try repo.commitGraphLookup(oid)) |meta| {
        out.tree = meta.tree;
        @memcpy(out.parents[0..meta.parent_count], meta.parents[0..meta.parent_count]);
        out.parent_count = meta.parent_count;
        out.committer_time = meta.committer_time;
        out.generation = meta.generation;
        return;
    }
    const object = try repo.object(oid);
    defer repo.allocator.free(object.data);
    if (object.kind != .commit) return error.NotCommit;
    try parseHeaderOf(repo, oid, object.data, out);
}

/// Peels tags to the target commit and loads its header, using the commit-graph
/// fast path when `start` is already a commit present in the graph.
pub fn peelCommitHeader(repo: Repo, start: Oid, out: *CommitHeader) !Oid {
    if (try repo.commitGraphLookup(start)) |meta| {
        out.tree = meta.tree;
        @memcpy(out.parents[0..meta.parent_count], meta.parents[0..meta.parent_count]);
        out.parent_count = meta.parent_count;
        out.committer_time = meta.committer_time;
        out.generation = meta.generation;
        return start;
    }
    const peeled = try peelObject(repo, start);
    defer repo.allocator.free(peeled.object.data);
    try parseHeaderOf(repo, peeled.oid, peeled.object.data, out);
    return peeled.oid;
}

fn resolveRevFast(cg: *commit_graph.Chain, io: std.Io, start_idx: u32, ops: []const u8) !objects.Oid {
    var cur_idx = start_idx;
    var pos: usize = 0;
    var total_steps: usize = 0;
    var fc: commit_graph.FastCommit = undefined;
    while (pos < ops.len) {
        const op = ops[pos];
        pos += 1;
        if (op == '~') {
            const start = pos;
            while (pos < ops.len and std.ascii.isDigit(ops[pos])) pos += 1;
            const count: usize = if (pos == start) 1 else std.fmt.parseInt(usize, ops[start..pos], 10) catch return error.UnknownRef;
            if (count > 0) {
                total_steps = try std.math.add(usize, total_steps, count);
                if (total_steps > max_commits) return error.TooManyCommits;
                for (0..count) |_| {
                    if (!try cg.loadFastInto(io, cur_idx, &fc)) return error.InvalidCommitGraph;
                    if (fc.parent_count == 0) return error.UnknownRef;
                    cur_idx = fc.parents[0];
                }
            }
        } else if (op == '^') {
            if (std.mem.startsWith(u8, ops[pos..], "{commit}")) {
                pos += 8;
                continue;
            }
            const start = pos;
            while (pos < ops.len and std.ascii.isDigit(ops[pos])) pos += 1;
            const parent_num: usize = if (pos == start) 1 else std.fmt.parseInt(usize, ops[start..pos], 10) catch return error.UnknownRef;
            if (parent_num > 0) {
                total_steps = try std.math.add(usize, total_steps, 1);
                if (total_steps > max_commits) return error.TooManyCommits;
                if (!try cg.loadFastInto(io, cur_idx, &fc)) return error.InvalidCommitGraph;
                if (parent_num > fc.parent_count) return error.UnknownRef;
                cur_idx = fc.parents[parent_num - 1];
            }
        } else {
            return error.UnknownRef;
        }
    }
    return (try cg.oidAt(io, cur_idx)) orelse return error.InvalidCommitGraph;
}

fn lookupCommitGraphIndex(repo: Repo, cg: *commit_graph.Chain, oid: Oid) !?u32 {
    if (try cg.lookupIndex(repo.allocator, repo.io, repo.common, oid)) |idx| return idx;
    const peeled = peel(repo, oid) catch return null;
    if (std.mem.eql(u8, &peeled, &oid)) return null;
    return cg.lookupIndex(repo.allocator, repo.io, repo.common, peeled);
}

/// Resolves a revision with optional iterative `~[N]`, `^[N]`, and `^{commit}` suffixes.
pub fn resolveRev(repo: Repo, input: []const u8) !objects.Oid {
    const first_op = std.mem.findAny(u8, input, "~^") orelse return repo.resolve(input);
    const ops = input[first_op..];
    if (std.mem.eql(u8, ops, "^{commit}")) return repo.resolve(input);
    if (first_op == 0) return error.UnknownRef;

    var current = try repo.resolve(input[0..first_op]);
    if (repo.cg) |cg| {
        if (try lookupCommitGraphIndex(repo, cg, current)) |start_idx| {
            if (resolveRevFast(cg, repo.io, start_idx, ops)) |oid| {
                return oid;
            } else |err| switch (err) {
                error.InvalidCommitGraph => {},
                else => return err,
            }
        }
    }

    var pos: usize = 0;
    var total_steps: usize = 0;
    var header: CommitHeader = undefined;
    while (pos < ops.len) {
        const op = ops[pos];
        pos += 1;
        if (op == '~') {
            const start = pos;
            while (pos < ops.len and std.ascii.isDigit(ops[pos])) pos += 1;
            const count: usize = if (pos == start) 1 else std.fmt.parseInt(usize, ops[start..pos], 10) catch return error.UnknownRef;
            if (count == 0) {
                current = try peel(repo, current);
            } else {
                total_steps = try std.math.add(usize, total_steps, count);
                if (total_steps > max_commits) return error.TooManyCommits;
                for (0..count) |_| {
                    _ = try peelCommitHeader(repo, current, &header);
                    if (header.parent_count == 0) return error.UnknownRef;
                    current = header.parents[0];
                }
            }
        } else if (op == '^') {
            if (std.mem.startsWith(u8, ops[pos..], "{commit}")) {
                pos += 8;
                current = try peel(repo, current);
                continue;
            }
            const start = pos;
            while (pos < ops.len and std.ascii.isDigit(ops[pos])) pos += 1;
            const parent_num: usize = if (pos == start) 1 else std.fmt.parseInt(usize, ops[start..pos], 10) catch return error.UnknownRef;
            if (parent_num == 0) {
                current = try peel(repo, current);
            } else {
                total_steps = try std.math.add(usize, total_steps, 1);
                if (total_steps > max_commits) return error.TooManyCommits;
                _ = try peelCommitHeader(repo, current, &header);
                if (parent_num > header.parent_count) return error.UnknownRef;
                current = header.parents[parent_num - 1];
            }
        } else {
            return error.UnknownRef;
        }
    }
    return current;
}

/// Returns owned OIDs, freed by the caller. Includes the starting commit.
pub fn reachable(repo: Repo, start: Oid) ![]Oid {
    var seen: std.AutoHashMapUnmanaged(Oid, void) = .empty;
    defer seen.deinit(repo.allocator);
    var pending: std.ArrayList(Oid) = .empty;
    errdefer pending.deinit(repo.allocator);

    var header: CommitHeader = undefined;
    const first_oid = try peelCommitHeader(repo, start, &header);
    var first_loaded = true;

    try seen.put(repo.allocator, first_oid, {});
    try pending.append(repo.allocator, first_oid);

    var cursor: usize = 0;
    while (cursor < pending.items.len) : (cursor += 1) {
        const oid = pending.items[cursor];
        if (first_loaded) {
            first_loaded = false;
        } else {
            try loadCommitHeader(repo, oid, &header);
        }
        for (header.parents[0..header.parent_count]) |parent| {
            const gop = try seen.getOrPut(repo.allocator, parent);
            if (gop.found_existing) continue;
            if (pending.items.len >= max_commits) return error.TooManyCommits;
            try pending.append(repo.allocator, parent);
        }
    }
    return pending.toOwnedSlice(repo.allocator);
}

fn firstParentSpineReaches(
    cg: *commit_graph.Chain,
    io: std.Io,
    desc_fc: *const commit_graph.FastCommit,
    anc_idx: u32,
    anc_gen: u32,
) !bool {
    var cur = desc_fc.*;
    const max_spine_steps: usize = 131_072;
    var steps: usize = 0;
    while (steps < max_spine_steps) : (steps += 1) {
        if (cur.parent_count == 0) return false;
        const p0 = cur.parents[0];
        if (p0 == anc_idx) return true;
        if (steps == 512) cg.ensureMmap(io);
        if (!try cg.loadFastInto(io, p0, &cur)) return error.InvalidCommitGraph;
        if (anc_gen > 0 and cur.generation > 0 and (cur.generation < anc_gen or (cur.generation == anc_gen and anc_gen < 0x3fffffff))) {
            return false;
        }
    }
    return false;
}

pub fn containsFast(
    allocator: std.mem.Allocator,
    cg: *commit_graph.Chain,
    io: std.Io,
    anc_idx: u32,
    desc_idx: u32,
) !bool {
    if (anc_idx == desc_idx) return true;
    var anc_fc: commit_graph.FastCommit = undefined;
    if (!try cg.loadFastInto(io, anc_idx, &anc_fc)) return error.InvalidCommitGraph;
    const anc_gen = anc_fc.generation;
    var cur_fc: commit_graph.FastCommit = undefined;
    if (!try cg.loadFastInto(io, desc_idx, &cur_fc)) return error.InvalidCommitGraph;

    if (anc_gen > 0 and cur_fc.generation > 0 and (cur_fc.generation < anc_gen or (cur_fc.generation == anc_gen and anc_gen < 0x3fffffff))) {
        return false;
    }

    if (try firstParentSpineReaches(cg, io, &cur_fc, anc_idx, anc_gen)) {
        return true;
    }

    var seen: FastU32Map = .empty;
    defer seen.deinit(allocator);
    var stack: std.ArrayList(u32) = .empty;
    defer stack.deinit(allocator);

    try seen.put(allocator, desc_idx, 1);
    try stack.append(allocator, desc_idx);

    var first_loaded = true;
    var visited: usize = 0;
    while (stack.pop()) |cur_idx| {
        visited += 1;
        if (visited > max_commits) return error.TooManyCommits;
        if (visited == 64) cg.ensureMmap(io);
        if (first_loaded) {
            first_loaded = false;
        } else {
            if (!try cg.loadFastInto(io, cur_idx, &cur_fc)) return error.InvalidCommitGraph;
        }
        if (anc_gen > 0 and cur_fc.generation > 0 and (cur_fc.generation < anc_gen or (cur_fc.generation == anc_gen and anc_gen < 0x3fffffff))) {
            continue;
        }
        var pi: usize = cur_fc.parent_count;
        while (pi > 0) {
            pi -= 1;
            const parent_idx = cur_fc.parents[pi];
            if (parent_idx == anc_idx) return true;
            if (seen.get(parent_idx) != null) continue;
            if (seen.count >= max_commits) return error.TooManyCommits;
            try seen.put(allocator, parent_idx, 1);
            try stack.append(allocator, parent_idx);
        }
    }
    return false;
}

pub fn contains(repo: Repo, ancestor: Oid, descendant: Oid) !bool {
    if (repo.cg) |cg| {
        if (try lookupCommitGraphIndex(repo, cg, ancestor)) |anc_idx| {
            if (try lookupCommitGraphIndex(repo, cg, descendant)) |desc_idx| {
                if (containsFast(repo.allocator, cg, repo.io, anc_idx, desc_idx)) |res| {
                    return res;
                } else |err| switch (err) {
                    error.InvalidCommitGraph => {},
                    else => return err,
                }
            }
        }
    }

    var anc_header: CommitHeader = undefined;
    const ancestor_commit = try peelCommitHeader(repo, ancestor, &anc_header);
    const anc_gen = anc_header.generation;

    var header: CommitHeader = undefined;
    const descendant_commit = try peelCommitHeader(repo, descendant, &header);

    if (std.mem.eql(u8, &ancestor_commit, &descendant_commit)) return true;
    if (anc_gen > 0 and header.generation > 0 and (header.generation < anc_gen or (header.generation == anc_gen and anc_gen < 0x3fffffff))) {
        return false;
    }

    var seen: std.AutoHashMapUnmanaged(Oid, void) = .empty;
    defer seen.deinit(repo.allocator);
    var pending: std.ArrayList(Oid) = .empty;
    defer pending.deinit(repo.allocator);

    try seen.put(repo.allocator, descendant_commit, {});
    try pending.append(repo.allocator, descendant_commit);

    var first_loaded = true;
    var cursor: usize = 0;
    while (cursor < pending.items.len) : (cursor += 1) {
        const oid = pending.items[cursor];
        if (first_loaded) {
            first_loaded = false;
        } else {
            try loadCommitHeader(repo, oid, &header);
        }
        if (anc_gen > 0 and header.generation > 0 and (header.generation < anc_gen or (header.generation == anc_gen and anc_gen < 0x3fffffff))) {
            continue;
        }
        for (header.parents[0..header.parent_count]) |parent| {
            if (std.mem.eql(u8, &parent, &ancestor_commit)) return true;
            const gop = try seen.getOrPut(repo.allocator, parent);
            if (gop.found_existing) continue;
            if (pending.items.len >= max_commits) return error.TooManyCommits;
            try pending.append(repo.allocator, parent);
        }
    }
    return false;
}

const WalkNode = struct {
    time: i64,
    parent_start: usize,
    parent_count: u8,
    color: u2,
    in_heap: bool,
    expanded: bool,
    needs_repaint: bool,
};

const FastWalkFlags = packed struct(u8) {
    color: u2,
    in_heap: bool,
    expanded: bool,
    needs_repaint: bool,
    pad: u3 = 0,
};

const FastWalkNode = struct {
    key: u64,
    parent_start: u32,
    parent_count: u8,
    flags: FastWalkFlags,
};

fn nodeHigher(comptime NodeType: type, comptime order_by_gen: bool, a: NodeType, b: NodeType) bool {
    if (order_by_gen) {
        if (a.generation != b.generation) return a.generation > b.generation;
    }
    return a.time > b.time;
}

fn heapPush(
    comptime NodeType: type,
    comptime order_by_gen: bool,
    allocator: std.mem.Allocator,
    heap: *std.ArrayList(u32),
    nodes: []const NodeType,
    index: u32,
) !void {
    try heap.append(allocator, index);
    var i = heap.items.len - 1;
    const item_node = nodes[index];
    while (i > 0) {
        const parent = (i - 1) / 2;
        const parent_idx = heap.items[parent];
        if (!nodeHigher(NodeType, order_by_gen, item_node, nodes[parent_idx])) break;
        heap.items[i] = parent_idx;
        i = parent;
    }
    heap.items[i] = index;
}

fn heapPop(
    comptime NodeType: type,
    comptime order_by_gen: bool,
    heap: *std.ArrayList(u32),
    nodes: []const NodeType,
) ?u32 {
    if (heap.items.len == 0) return null;
    const top = heap.items[0];
    const last = heap.pop() orelse return top;
    const len = heap.items.len;
    if (len == 0) return top;
    const last_node = nodes[last];
    var i: usize = 0;
    while (i * 2 + 1 < len) {
        const left = i * 2 + 1;
        const right = left + 1;
        var largest = left;
        var largest_idx = heap.items[left];
        var largest_node = nodes[largest_idx];
        if (right < len) {
            const right_idx = heap.items[right];
            const right_node = nodes[right_idx];
            if (nodeHigher(NodeType, order_by_gen, right_node, largest_node)) {
                largest = right;
                largest_idx = right_idx;
                largest_node = right_node;
            }
        }
        if (!nodeHigher(NodeType, order_by_gen, largest_node, last_node)) break;
        heap.items[i] = largest_idx;
        i = largest;
    }
    heap.items[i] = last;
    return top;
}

const FastHeapItem = struct {
    key: u64,
    idx: u32,
};

inline fn fastWalkKey(comptime order_by_gen: bool, generation: u32, time: i64) u64 {
    if (order_by_gen) {
        return (@as(u64, generation) << 34) | (@as(u64, @bitCast(time)) & 0x3ffffffff);
    }
    return @as(u64, @bitCast(time)) ^ (@as(u64, 1) << 63);
}

fn fastHeapPush(allocator: std.mem.Allocator, heap: *std.ArrayList(FastHeapItem), item: FastHeapItem) !void {
    try heap.append(allocator, item);
    var i = heap.items.len - 1;
    const key = item.key;
    while (i > 0) {
        const parent = (i - 1) >> 2;
        const parent_item = heap.items[parent];
        if (key <= parent_item.key) break;
        heap.items[i] = parent_item;
        i = parent;
    }
    heap.items[i] = item;
}

fn fastHeapPop(heap: *std.ArrayList(FastHeapItem)) ?u32 {
    const items = heap.items;
    if (items.len == 0) return null;
    const top = items[0].idx;
    const last = heap.pop() orelse return top;
    const len = heap.items.len;
    if (len == 0) return top;
    const last_key = last.key;
    var i: usize = 0;
    while ((i << 2) + 1 < len) {
        const c0 = (i << 2) + 1;
        var best = c0;
        var best_item = heap.items[c0];
        const end = @min(c0 + 4, len);
        var c = c0 + 1;
        while (c < end) : (c += 1) {
            const cand = heap.items[c];
            if (cand.key > best_item.key) {
                best = c;
                best_item = cand;
            }
        }
        if (best_item.key <= last_key) break;
        heap.items[i] = best_item;
        i = best;
    }
    heap.items[i] = last;
    return top;
}

/// Compact open-addressed `u32 -> u32` map using 1-instruction multiplicative hashing.
/// Keys must not equal `std.math.maxInt(u32)` (commit-graph indices are bounded by `max_chain_commits`).
pub const FastU32Map = struct {
    const Slot = struct {
        key: u32,
        val: u32,
    };
    const empty_key: u32 = std.math.maxInt(u32);

    slots: []Slot = &.{},
    count: usize = 0,

    pub const empty: FastU32Map = .{};

    pub fn deinit(self: *FastU32Map, allocator: std.mem.Allocator) void {
        if (self.slots.len > 0) allocator.free(self.slots);
        self.slots = &.{};
        self.count = 0;
    }

    inline fn hashSlot(key: u32, mask: usize) usize {
        const h: u32 = (key *% 0x9e3779b1) >> 1;
        return @as(usize, h) & mask;
    }

    pub inline fn get(self: *const FastU32Map, key: u32) ?u32 {
        if (self.slots.len == 0) return null;
        const mask = self.slots.len - 1;
        var pos = hashSlot(key, mask);
        for (0..self.slots.len) |_| {
            const slot = self.slots[pos];
            if (slot.key == key) return slot.val;
            if (slot.key == empty_key) return null;
            pos = (pos + 1) & mask;
        }
        return null;
    }

    pub fn put(self: *FastU32Map, allocator: std.mem.Allocator, key: u32, val: u32) !void {
        if (self.slots.len == 0 or (self.count + 1) * 8 >= self.slots.len * 5) {
            try self.grow(allocator);
        }
        const mask = self.slots.len - 1;
        var pos = hashSlot(key, mask);
        for (0..self.slots.len) |_| {
            const slot = &self.slots[pos];
            if (slot.key == empty_key) {
                slot.* = .{ .key = key, .val = val };
                self.count += 1;
                return;
            }
            if (slot.key == key) {
                slot.val = val;
                return;
            }
            pos = (pos + 1) & mask;
        }
        return error.OutOfMemory;
    }

    fn grow(self: *FastU32Map, allocator: std.mem.Allocator) !void {
        const new_len: usize = if (self.slots.len == 0) 256 else try std.math.mul(usize, self.slots.len, 2);
        const new_slots = try allocator.alloc(Slot, new_len);
        @memset(new_slots, .{ .key = empty_key, .val = 0 });
        const mask = new_len - 1;
        for (self.slots) |slot| {
            if (slot.key == empty_key) continue;
            var pos = hashSlot(slot.key, mask);
            while (new_slots[pos].key != empty_key) {
                pos = (pos + 1) & mask;
            }
            new_slots[pos] = slot;
        }
        if (self.slots.len > 0) allocator.free(self.slots);
        self.slots = new_slots;
    }
};

fn aheadBehindFastWalk(
    comptime order_by_gen: bool,
    allocator: std.mem.Allocator,
    cg: *commit_graph.Chain,
    io: std.Io,
    left_idx: u32,
    left_fc: *const commit_graph.FastCommit,
    right_idx: u32,
    right_fc: *const commit_graph.FastCommit,
) !AheadBehind {
    var idx_map: FastU32Map = .empty;
    defer idx_map.deinit(allocator);
    var nodes: std.ArrayList(FastWalkNode) = .empty;
    defer nodes.deinit(allocator);
    var edges: std.ArrayList(u32) = .empty;
    defer edges.deinit(allocator);
    var heap: std.ArrayList(FastHeapItem) = .empty;
    defer heap.deinit(allocator);

    const left_key = fastWalkKey(order_by_gen, left_fc.generation, left_fc.committer_time);
    const left_parent_start = std.math.cast(u32, edges.items.len) orelse return error.TooManyCommits;
    try edges.appendSlice(allocator, left_fc.parents[0..left_fc.parent_count]);
    const left_parent_count = std.math.cast(u8, left_fc.parent_count) orelse return error.TooManyParents;
    try nodes.append(allocator, .{
        .key = left_key,
        .parent_start = left_parent_start,
        .parent_count = left_parent_count,
        .flags = .{ .color = 1, .in_heap = true, .expanded = false, .needs_repaint = false },
    });
    try idx_map.put(allocator, left_idx, 0);
    try fastHeapPush(allocator, &heap, .{ .key = left_key, .idx = 0 });

    const right_key = fastWalkKey(order_by_gen, right_fc.generation, right_fc.committer_time);
    const right_parent_start = std.math.cast(u32, edges.items.len) orelse return error.TooManyCommits;
    try edges.appendSlice(allocator, right_fc.parents[0..right_fc.parent_count]);
    const right_parent_count = std.math.cast(u8, right_fc.parent_count) orelse return error.TooManyParents;
    try nodes.append(allocator, .{
        .key = right_key,
        .parent_start = right_parent_start,
        .parent_count = right_parent_count,
        .flags = .{ .color = 2, .in_heap = true, .expanded = false, .needs_repaint = false },
    });
    try idx_map.put(allocator, right_idx, 1);
    try fastHeapPush(allocator, &heap, .{ .key = right_key, .idx = 1 });

    var non_common_in_heap: usize = 2;
    var repaint_in_heap: usize = 0;
    var fc: commit_graph.FastCommit = undefined;

    const max_pops = max_commits * 2;
    var pops: usize = 0;
    while (non_common_in_heap > 0 or repaint_in_heap > 0) {
        if (pops >= max_pops) return error.TooManyCommits;
        pops += 1;
        const idx = fastHeapPop(&heap) orelse break;
        const color = nodes.items[idx].flags.color;
        const parent_start: usize = nodes.items[idx].parent_start;
        const parent_count: usize = nodes.items[idx].parent_count;
        nodes.items[idx].flags.in_heap = false;
        if (color != 3) {
            non_common_in_heap -= 1;
        } else if (nodes.items[idx].flags.needs_repaint) {
            nodes.items[idx].flags.needs_repaint = false;
            repaint_in_heap -= 1;
        }
        nodes.items[idx].flags.expanded = true;

        for (0..parent_count) |p_i| {
            const parent_cg_idx = edges.items[parent_start + p_i];
            if (idx_map.get(parent_cg_idx)) |p_idx| {
                const old_color = nodes.items[p_idx].flags.color;
                const new_color = old_color | color;
                if (new_color != old_color) {
                    nodes.items[p_idx].flags.color = new_color;
                    if (old_color != 3 and new_color == 3) {
                        if (nodes.items[p_idx].flags.in_heap) {
                            non_common_in_heap -= 1;
                            if (nodes.items[p_idx].flags.expanded or !order_by_gen) {
                                nodes.items[p_idx].flags.needs_repaint = true;
                                repaint_in_heap += 1;
                            }
                        } else if (nodes.items[p_idx].flags.expanded) {
                            nodes.items[p_idx].flags.in_heap = true;
                            nodes.items[p_idx].flags.needs_repaint = true;
                            repaint_in_heap += 1;
                            try fastHeapPush(allocator, &heap, .{
                                .key = nodes.items[p_idx].key,
                                .idx = p_idx,
                            });
                        }
                    }
                }
            } else {
                if (color == 3 and non_common_in_heap == 0) continue;
                if (nodes.items.len >= max_commits) return error.TooManyCommits;
                if (!try cg.loadFastInto(io, parent_cg_idx, &fc)) return error.InvalidCommitGraph;
                if (order_by_gen and fc.generation == 0) return error.MissingGeneration;
                const new_key = fastWalkKey(order_by_gen, fc.generation, fc.committer_time);
                const new_idx = std.math.cast(u32, nodes.items.len) orelse return error.TooManyCommits;
                const new_parent_start = std.math.cast(u32, edges.items.len) orelse return error.TooManyCommits;
                try edges.appendSlice(allocator, fc.parents[0..fc.parent_count]);
                const new_parent_count = std.math.cast(u8, fc.parent_count) orelse return error.TooManyParents;
                try nodes.append(allocator, .{
                    .key = new_key,
                    .parent_start = new_parent_start,
                    .parent_count = new_parent_count,
                    .flags = .{ .color = color, .in_heap = true, .expanded = false, .needs_repaint = false },
                });
                try idx_map.put(allocator, parent_cg_idx, new_idx);
                try fastHeapPush(allocator, &heap, .{ .key = new_key, .idx = new_idx });
                if (color != 3) non_common_in_heap += 1;
            }
        }
    }

    var ahead: usize = 0;
    var behind: usize = 0;
    for (nodes.items) |node| {
        if (node.flags.color == 1) ahead += 1 else if (node.flags.color == 2) behind += 1;
    }
    return .{ .ahead = ahead, .behind = behind };
}

/// Computes commits reachable only from `left_idx` (`ahead`) and only from `right_idx` (`behind`)
/// directly on commit-graph `u32` global indices without OID lookups.
pub fn aheadBehindFast(
    allocator: std.mem.Allocator,
    cg: *commit_graph.Chain,
    io: std.Io,
    left_idx: u32,
    right_idx: u32,
) !AheadBehind {
    if (left_idx == right_idx) {
        return .{ .ahead = 0, .behind = 0 };
    }

    var left_fc: commit_graph.FastCommit = undefined;
    if (!try cg.loadFastInto(io, left_idx, &left_fc)) return error.InvalidCommitGraph;
    var right_fc: commit_graph.FastCommit = undefined;
    if (!try cg.loadFastInto(io, right_idx, &right_fc)) return error.InvalidCommitGraph;

    return aheadBehindFastWalk(false, allocator, cg, io, left_idx, &left_fc, right_idx, &right_fc);
}

/// Computes commits reachable only from `left` (`ahead`) and only from `right` (`behind`)
/// in a single bounded two-color timestamp-ordered walk.
pub fn aheadBehind(repo: Repo, left: Oid, right: Oid) !AheadBehind {
    if (repo.cg) |cg| {
        if (try lookupCommitGraphIndex(repo, cg, left)) |left_idx| {
            if (try lookupCommitGraphIndex(repo, cg, right)) |right_idx| {
                if (aheadBehindFast(repo.allocator, cg, repo.io, left_idx, right_idx)) |res| {
                    return res;
                } else |err| switch (err) {
                    error.InvalidCommitGraph => {},
                    else => return err,
                }
            }
        }
    }

    var left_header: CommitHeader = undefined;
    const left_oid = try peelCommitHeader(repo, left, &left_header);
    var right_header: CommitHeader = undefined;
    const right_oid = try peelCommitHeader(repo, right, &right_header);

    if (std.mem.eql(u8, &left_oid, &right_oid)) {
        return .{ .ahead = 0, .behind = 0 };
    }

    var oid_to_idx: std.AutoHashMapUnmanaged(Oid, u32) = .empty;
    defer oid_to_idx.deinit(repo.allocator);
    var nodes: std.ArrayList(WalkNode) = .empty;
    defer nodes.deinit(repo.allocator);
    var edges: std.ArrayList(Oid) = .empty;
    defer edges.deinit(repo.allocator);
    var heap: std.ArrayList(u32) = .empty;
    defer heap.deinit(repo.allocator);

    const left_parent_start = edges.items.len;
    try edges.appendSlice(repo.allocator, left_header.parents[0..left_header.parent_count]);
    const left_parent_count = std.math.cast(u8, left_header.parent_count) orelse return error.TooManyParents;
    try nodes.append(repo.allocator, .{
        .time = left_header.committer_time,
        .parent_start = left_parent_start,
        .parent_count = left_parent_count,
        .color = 1,
        .in_heap = true,
        .expanded = false,
        .needs_repaint = false,
    });
    try oid_to_idx.put(repo.allocator, left_oid, 0);
    try heapPush(WalkNode, false, repo.allocator, &heap, nodes.items, 0);

    const right_parent_start = edges.items.len;
    try edges.appendSlice(repo.allocator, right_header.parents[0..right_header.parent_count]);
    const right_parent_count = std.math.cast(u8, right_header.parent_count) orelse return error.TooManyParents;
    try nodes.append(repo.allocator, .{
        .time = right_header.committer_time,
        .parent_start = right_parent_start,
        .parent_count = right_parent_count,
        .color = 2,
        .in_heap = true,
        .expanded = false,
        .needs_repaint = false,
    });
    try oid_to_idx.put(repo.allocator, right_oid, 1);
    try heapPush(WalkNode, false, repo.allocator, &heap, nodes.items, 1);

    var header: CommitHeader = undefined;
    var non_common_in_heap: usize = 2;
    var repaint_in_heap: usize = 0;

    const max_pops = max_commits * 2;
    var pops: usize = 0;
    while (non_common_in_heap > 0 or repaint_in_heap > 0) {
        if (pops >= max_pops) return error.TooManyCommits;
        pops += 1;
        const idx = heapPop(WalkNode, false, &heap, nodes.items) orelse break;
        const color = nodes.items[idx].color;
        const parent_start = nodes.items[idx].parent_start;
        const parent_count: usize = nodes.items[idx].parent_count;
        nodes.items[idx].in_heap = false;
        if (color != 3) {
            non_common_in_heap -= 1;
        } else if (nodes.items[idx].needs_repaint) {
            nodes.items[idx].needs_repaint = false;
            repaint_in_heap -= 1;
        }
        nodes.items[idx].expanded = true;

        for (0..parent_count) |p_i| {
            const parent_oid = edges.items[parent_start + p_i];
            if (oid_to_idx.get(parent_oid)) |p_idx| {
                const old_color = nodes.items[p_idx].color;
                const new_color = old_color | color;
                if (new_color != old_color) {
                    nodes.items[p_idx].color = new_color;
                    if (old_color != 3 and new_color == 3) {
                        if (nodes.items[p_idx].in_heap) {
                            non_common_in_heap -= 1;
                            nodes.items[p_idx].needs_repaint = true;
                            repaint_in_heap += 1;
                        } else if (nodes.items[p_idx].expanded) {
                            nodes.items[p_idx].in_heap = true;
                            nodes.items[p_idx].needs_repaint = true;
                            repaint_in_heap += 1;
                            try heapPush(WalkNode, false, repo.allocator, &heap, nodes.items, p_idx);
                        }
                    }
                }
            } else {
                if (color == 3 and non_common_in_heap == 0) continue;
                if (nodes.items.len >= max_commits) return error.TooManyCommits;
                try loadCommitHeader(repo, parent_oid, &header);
                const new_idx = std.math.cast(u32, nodes.items.len) orelse return error.TooManyCommits;
                const new_parent_start = edges.items.len;
                try edges.appendSlice(repo.allocator, header.parents[0..header.parent_count]);
                const new_parent_count = std.math.cast(u8, header.parent_count) orelse return error.TooManyParents;
                try nodes.append(repo.allocator, .{
                    .time = header.committer_time,
                    .parent_start = new_parent_start,
                    .parent_count = new_parent_count,
                    .color = color,
                    .in_heap = true,
                    .expanded = false,
                    .needs_repaint = false,
                });
                try oid_to_idx.put(repo.allocator, parent_oid, new_idx);
                try heapPush(WalkNode, false, repo.allocator, &heap, nodes.items, new_idx);
                if (color != 3) non_common_in_heap += 1;
            }
        }
    }

    var ahead: usize = 0;
    var behind: usize = 0;
    for (nodes.items) |node| {
        if (node.color == 1) ahead += 1 else if (node.color == 2) behind += 1;
    }
    return .{ .ahead = ahead, .behind = behind };
}

const MergeBaseNode = struct {
    oid: Oid,
    time: i64,
    parent_start: usize,
    parent_count: u8,
    flags: u3,
    in_heap: bool,
    expanded: bool,
    needs_repaint: bool,
};

const MergeBaseCandidate = struct {
    oid: Oid,
    time: i64,
};

fn candidateNewer(_: void, a: MergeBaseCandidate, b: MergeBaseCandidate) bool {
    if (a.time != b.time) return a.time > b.time;
    return std.mem.order(u8, &a.oid, &b.oid) == .lt;
}

const FastMergeBaseNode = struct {
    cg_idx: u32,
    generation: u32,
    time: i64,
    parent_start: usize,
    parent_count: u8,
    flags: u3,
    in_heap: bool,
    expanded: bool,
    needs_repaint: bool,
};

const FastMergeBaseCandidate = struct {
    cg_idx: u32,
    oid: Oid,
    time: i64,
};

fn fastCandidateNewer(_: void, a: FastMergeBaseCandidate, b: FastMergeBaseCandidate) bool {
    if (a.time != b.time) return a.time > b.time;
    return std.mem.order(u8, &a.oid, &b.oid) == .lt;
}

fn mergeBaseFastWalk(
    comptime order_by_gen: bool,
    allocator: std.mem.Allocator,
    cg: *commit_graph.Chain,
    io: std.Io,
    left_idx: u32,
    left_fc: *const commit_graph.FastCommit,
    right_idx: u32,
    right_fc: *const commit_graph.FastCommit,
) !?Oid {
    const flag_left: u3 = 1;
    const flag_right: u3 = 2;
    const flag_both: u3 = 3;
    const flag_stale: u3 = 4;

    var idx_map: FastU32Map = .empty;
    defer idx_map.deinit(allocator);
    var nodes: std.ArrayList(FastMergeBaseNode) = .empty;
    defer nodes.deinit(allocator);
    var edges: std.ArrayList(u32) = .empty;
    defer edges.deinit(allocator);
    var heap: std.ArrayList(FastHeapItem) = .empty;
    defer heap.deinit(allocator);

    const left_parent_start = edges.items.len;
    try edges.appendSlice(allocator, left_fc.parents[0..left_fc.parent_count]);
    const left_parent_count = std.math.cast(u8, left_fc.parent_count) orelse return error.TooManyParents;
    try nodes.append(allocator, .{
        .cg_idx = left_idx,
        .generation = left_fc.generation,
        .time = left_fc.committer_time,
        .parent_start = left_parent_start,
        .parent_count = left_parent_count,
        .flags = flag_left,
        .in_heap = true,
        .expanded = false,
        .needs_repaint = false,
    });
    try idx_map.put(allocator, left_idx, 0);
    try fastHeapPush(allocator, &heap, .{
        .key = fastWalkKey(order_by_gen, left_fc.generation, left_fc.committer_time),
        .idx = 0,
    });

    const right_parent_start = edges.items.len;
    try edges.appendSlice(allocator, right_fc.parents[0..right_fc.parent_count]);
    const right_parent_count = std.math.cast(u8, right_fc.parent_count) orelse return error.TooManyParents;
    try nodes.append(allocator, .{
        .cg_idx = right_idx,
        .generation = right_fc.generation,
        .time = right_fc.committer_time,
        .parent_start = right_parent_start,
        .parent_count = right_parent_count,
        .flags = flag_right,
        .in_heap = true,
        .expanded = false,
        .needs_repaint = false,
    });
    try idx_map.put(allocator, right_idx, 1);
    try fastHeapPush(allocator, &heap, .{
        .key = fastWalkKey(order_by_gen, right_fc.generation, right_fc.committer_time),
        .idx = 1,
    });

    var active_in_heap: usize = 2;
    var repaint_in_heap: usize = 0;
    var fc: commit_graph.FastCommit = undefined;

    const max_pops = max_commits * 4;
    var pops: usize = 0;
    while (active_in_heap > 0 or repaint_in_heap > 0) {
        if (pops >= max_pops) return error.TooManyCommits;
        pops += 1;
        const idx = fastHeapPop(&heap) orelse break;
        const flags = nodes.items[idx].flags;
        const parent_start = nodes.items[idx].parent_start;
        const parent_count: usize = nodes.items[idx].parent_count;
        nodes.items[idx].in_heap = false;
        if ((flags & flag_stale) == 0) {
            active_in_heap -= 1;
        }
        if (nodes.items[idx].needs_repaint) {
            nodes.items[idx].needs_repaint = false;
            repaint_in_heap -= 1;
        }
        nodes.items[idx].expanded = true;

        const prop_flags: u3 = if ((flags & flag_both) == flag_both)
            (flag_both | flag_stale)
        else
            flags;

        for (0..parent_count) |p_i| {
            const parent_cg_idx = edges.items[parent_start + p_i];
            if (idx_map.get(parent_cg_idx)) |p_idx| {
                const old_flags = nodes.items[p_idx].flags;
                const new_flags = old_flags | prop_flags;
                if (new_flags != old_flags) {
                    if (p_idx == 0 and (new_flags & flag_both) == flag_both) {
                        return (try cg.oidAt(io, left_idx)) orelse return error.InvalidCommitGraph;
                    }
                    if (p_idx == 1 and (new_flags & flag_both) == flag_both) {
                        return (try cg.oidAt(io, right_idx)) orelse return error.InvalidCommitGraph;
                    }
                    nodes.items[p_idx].flags = new_flags;
                    if (nodes.items[p_idx].in_heap) {
                        if ((old_flags & flag_stale) == 0 and (new_flags & flag_stale) != 0) {
                            active_in_heap -= 1;
                        }
                        if (nodes.items[p_idx].expanded and !nodes.items[p_idx].needs_repaint) {
                            nodes.items[p_idx].needs_repaint = true;
                            repaint_in_heap += 1;
                        }
                    } else if (nodes.items[p_idx].expanded) {
                        nodes.items[p_idx].in_heap = true;
                        if ((new_flags & flag_stale) == 0) {
                            active_in_heap += 1;
                        } else {
                            nodes.items[p_idx].needs_repaint = true;
                            repaint_in_heap += 1;
                        }
                        try fastHeapPush(allocator, &heap, .{
                            .key = fastWalkKey(order_by_gen, nodes.items[p_idx].generation, nodes.items[p_idx].time),
                            .idx = p_idx,
                        });
                    }
                }
            } else {
                if ((prop_flags & flag_stale) != 0 and active_in_heap == 0) continue;
                if (nodes.items.len >= max_commits) return error.TooManyCommits;
                if (!try cg.loadFastInto(io, parent_cg_idx, &fc)) return error.InvalidCommitGraph;
                if (order_by_gen and fc.generation == 0) return error.MissingGeneration;
                const new_idx = std.math.cast(u32, nodes.items.len) orelse return error.TooManyCommits;
                const new_parent_start = edges.items.len;
                try edges.appendSlice(allocator, fc.parents[0..fc.parent_count]);
                const new_parent_count = std.math.cast(u8, fc.parent_count) orelse return error.TooManyParents;
                try nodes.append(allocator, .{
                    .cg_idx = parent_cg_idx,
                    .generation = fc.generation,
                    .time = fc.committer_time,
                    .parent_start = new_parent_start,
                    .parent_count = new_parent_count,
                    .flags = prop_flags,
                    .in_heap = true,
                    .expanded = false,
                    .needs_repaint = false,
                });
                try idx_map.put(allocator, parent_cg_idx, new_idx);
                try fastHeapPush(allocator, &heap, .{
                    .key = fastWalkKey(order_by_gen, fc.generation, fc.committer_time),
                    .idx = new_idx,
                });
                if ((prop_flags & flag_stale) == 0) active_in_heap += 1;
            }
        }
    }

    var candidates: std.ArrayList(FastMergeBaseCandidate) = .empty;
    defer candidates.deinit(allocator);
    for (nodes.items) |node| {
        if (node.flags == flag_both) {
            try candidates.append(allocator, .{
                .cg_idx = node.cg_idx,
                .oid = @splat(0),
                .time = node.time,
            });
        }
    }

    if (candidates.items.len == 0) return null;
    if (candidates.items.len == 1) {
        return (try cg.oidAt(io, candidates.items[0].cg_idx)) orelse return error.InvalidCommitGraph;
    }

    for (candidates.items) |*cand| {
        cand.oid = (try cg.oidAt(io, cand.cg_idx)) orelse return error.InvalidCommitGraph;
    }
    std.mem.sort(FastMergeBaseCandidate, candidates.items, {}, fastCandidateNewer);
    for (candidates.items, 0..) |cand, i| {
        var redundant = false;
        for (candidates.items, 0..) |other, j| {
            if (i == j) continue;
            if (try containsFast(allocator, cg, io, cand.cg_idx, other.cg_idx)) {
                redundant = true;
                break;
            }
        }
        if (!redundant) return cand.oid;
    }
    return candidates.items[0].oid;
}

/// Computes the best (lowest) common ancestor of `left_idx` and `right_idx` directly on
/// commit-graph `u32` global indices, resolving the winning OID once at the end.
pub fn mergeBaseFast(
    allocator: std.mem.Allocator,
    cg: *commit_graph.Chain,
    io: std.Io,
    left_idx: u32,
    right_idx: u32,
) !?Oid {
    if (left_idx == right_idx) {
        return (try cg.oidAt(io, left_idx)) orelse return error.InvalidCommitGraph;
    }

    var left_fc: commit_graph.FastCommit = undefined;
    if (!try cg.loadFastInto(io, left_idx, &left_fc)) return error.InvalidCommitGraph;
    var right_fc: commit_graph.FastCommit = undefined;
    if (!try cg.loadFastInto(io, right_idx, &right_fc)) return error.InvalidCommitGraph;

    if (left_fc.generation > 0 and right_fc.generation > 0) {
        if (left_fc.generation < right_fc.generation) {
            if (try firstParentSpineReaches(cg, io, &right_fc, left_idx, left_fc.generation)) {
                return (try cg.oidAt(io, left_idx)) orelse return error.InvalidCommitGraph;
            }
        } else if (right_fc.generation < left_fc.generation) {
            if (try firstParentSpineReaches(cg, io, &left_fc, right_idx, right_fc.generation)) {
                return (try cg.oidAt(io, right_idx)) orelse return error.InvalidCommitGraph;
            }
        }
        return mergeBaseFastWalk(true, allocator, cg, io, left_idx, &left_fc, right_idx, &right_fc) catch |err| switch (err) {
            error.MissingGeneration => mergeBaseFastWalk(false, allocator, cg, io, left_idx, &left_fc, right_idx, &right_fc),
            else => return err,
        };
    }
    return mergeBaseFastWalk(false, allocator, cg, io, left_idx, &left_fc, right_idx, &right_fc);
}

/// Computes the best (lowest) common ancestor of `left_input` and `right_input`,
/// picking the newest `committer_time` on ties, or `null` if their histories are disjoint.
pub fn mergeBase(repo: Repo, left_input: Oid, right_input: Oid) !?Oid {
    if (repo.cg) |cg| {
        if (try lookupCommitGraphIndex(repo, cg, left_input)) |left_idx| {
            if (try lookupCommitGraphIndex(repo, cg, right_input)) |right_idx| {
                if (mergeBaseFast(repo.allocator, cg, repo.io, left_idx, right_idx)) |res| {
                    return res;
                } else |err| switch (err) {
                    error.InvalidCommitGraph => {},
                    else => return err,
                }
            }
        }
    }

    var left_header: CommitHeader = undefined;
    const left_oid = try peelCommitHeader(repo, left_input, &left_header);
    var right_header: CommitHeader = undefined;
    const right_oid = try peelCommitHeader(repo, right_input, &right_header);

    if (std.mem.eql(u8, &left_oid, &right_oid)) {
        return left_oid;
    }

    const flag_left: u3 = 1;
    const flag_right: u3 = 2;
    const flag_both: u3 = 3;
    const flag_stale: u3 = 4;

    var oid_to_idx: std.AutoHashMapUnmanaged(Oid, u32) = .empty;
    defer oid_to_idx.deinit(repo.allocator);
    var nodes: std.ArrayList(MergeBaseNode) = .empty;
    defer nodes.deinit(repo.allocator);
    var edges: std.ArrayList(Oid) = .empty;
    defer edges.deinit(repo.allocator);
    var heap: std.ArrayList(u32) = .empty;
    defer heap.deinit(repo.allocator);

    const left_parent_start = edges.items.len;
    try edges.appendSlice(repo.allocator, left_header.parents[0..left_header.parent_count]);
    const left_parent_count = std.math.cast(u8, left_header.parent_count) orelse return error.TooManyParents;
    try nodes.append(repo.allocator, .{
        .oid = left_oid,
        .time = left_header.committer_time,
        .parent_start = left_parent_start,
        .parent_count = left_parent_count,
        .flags = flag_left,
        .in_heap = true,
        .expanded = false,
        .needs_repaint = false,
    });
    try oid_to_idx.put(repo.allocator, left_oid, 0);
    try heapPush(MergeBaseNode, false, repo.allocator, &heap, nodes.items, 0);

    const right_parent_start = edges.items.len;
    try edges.appendSlice(repo.allocator, right_header.parents[0..right_header.parent_count]);
    const right_parent_count = std.math.cast(u8, right_header.parent_count) orelse return error.TooManyParents;
    try nodes.append(repo.allocator, .{
        .oid = right_oid,
        .time = right_header.committer_time,
        .parent_start = right_parent_start,
        .parent_count = right_parent_count,
        .flags = flag_right,
        .in_heap = true,
        .expanded = false,
        .needs_repaint = false,
    });
    try oid_to_idx.put(repo.allocator, right_oid, 1);
    try heapPush(MergeBaseNode, false, repo.allocator, &heap, nodes.items, 1);

    var header: CommitHeader = undefined;
    var active_in_heap: usize = 2;
    var repaint_in_heap: usize = 0;

    const max_pops = max_commits * 4;
    var pops: usize = 0;
    while (active_in_heap > 0 or repaint_in_heap > 0) {
        if (pops >= max_pops) return error.TooManyCommits;
        pops += 1;
        const idx = heapPop(MergeBaseNode, false, &heap, nodes.items) orelse break;
        const flags = nodes.items[idx].flags;
        const parent_start = nodes.items[idx].parent_start;
        const parent_count: usize = nodes.items[idx].parent_count;
        nodes.items[idx].in_heap = false;
        if ((flags & flag_stale) == 0) {
            active_in_heap -= 1;
        }
        if (nodes.items[idx].needs_repaint) {
            nodes.items[idx].needs_repaint = false;
            repaint_in_heap -= 1;
        }
        nodes.items[idx].expanded = true;

        const prop_flags: u3 = if ((flags & flag_both) == flag_both)
            (flag_both | flag_stale)
        else
            flags;

        for (0..parent_count) |p_i| {
            const parent_oid = edges.items[parent_start + p_i];
            if (oid_to_idx.get(parent_oid)) |p_idx| {
                const old_flags = nodes.items[p_idx].flags;
                const new_flags = old_flags | prop_flags;
                if (new_flags != old_flags) {
                    if (p_idx == 0 and (new_flags & flag_both) == flag_both) return left_oid;
                    if (p_idx == 1 and (new_flags & flag_both) == flag_both) return right_oid;
                    nodes.items[p_idx].flags = new_flags;
                    if (nodes.items[p_idx].in_heap) {
                        if ((old_flags & flag_stale) == 0 and (new_flags & flag_stale) != 0) {
                            active_in_heap -= 1;
                        }
                        if (nodes.items[p_idx].expanded and !nodes.items[p_idx].needs_repaint) {
                            nodes.items[p_idx].needs_repaint = true;
                            repaint_in_heap += 1;
                        }
                    } else if (nodes.items[p_idx].expanded) {
                        nodes.items[p_idx].in_heap = true;
                        if ((new_flags & flag_stale) == 0) {
                            active_in_heap += 1;
                        } else {
                            nodes.items[p_idx].needs_repaint = true;
                            repaint_in_heap += 1;
                        }
                        try heapPush(MergeBaseNode, false, repo.allocator, &heap, nodes.items, p_idx);
                    }
                }
            } else {
                if ((prop_flags & flag_stale) != 0 and active_in_heap == 0) continue;
                if (nodes.items.len >= max_commits) return error.TooManyCommits;
                try loadCommitHeader(repo, parent_oid, &header);
                const new_idx = std.math.cast(u32, nodes.items.len) orelse return error.TooManyCommits;
                const new_parent_start = edges.items.len;
                try edges.appendSlice(repo.allocator, header.parents[0..header.parent_count]);
                const new_parent_count = std.math.cast(u8, header.parent_count) orelse return error.TooManyParents;
                try nodes.append(repo.allocator, .{
                    .oid = parent_oid,
                    .time = header.committer_time,
                    .parent_start = new_parent_start,
                    .parent_count = new_parent_count,
                    .flags = prop_flags,
                    .in_heap = true,
                    .expanded = false,
                    .needs_repaint = false,
                });
                try oid_to_idx.put(repo.allocator, parent_oid, new_idx);
                try heapPush(MergeBaseNode, false, repo.allocator, &heap, nodes.items, new_idx);
                if ((prop_flags & flag_stale) == 0) active_in_heap += 1;
            }
        }
    }

    var candidates: std.ArrayList(MergeBaseCandidate) = .empty;
    defer candidates.deinit(repo.allocator);
    for (nodes.items) |node| {
        if (node.flags == flag_both) {
            try candidates.append(repo.allocator, .{ .oid = node.oid, .time = node.time });
        }
    }

    if (candidates.items.len == 0) return null;
    if (candidates.items.len == 1) return candidates.items[0].oid;

    std.mem.sort(MergeBaseCandidate, candidates.items, {}, candidateNewer);
    for (candidates.items, 0..) |cand, i| {
        var redundant = false;
        for (candidates.items, 0..) |other, j| {
            if (i == j) continue;
            if (try contains(repo, cand.oid, other.oid)) {
                redundant = true;
                break;
            }
        }
        if (!redundant) return cand.oid;
    }
    return candidates.items[0].oid;
}

pub fn differenceCount(repo: Repo, excluded: ?Oid, tip: Oid) !usize {
    if (excluded) |base| {
        const counts = try aheadBehind(repo, tip, base);
        return counts.ahead;
    }
    const included = try reachable(repo, tip);
    defer repo.allocator.free(included);
    return included.len;
}

/// In-memory commit graph rooted at a single tip for O(C + T) tag/describe queries.
pub const CommitGraph = struct {
    pub const Node = struct {
        oid: Oid,
        committer_time: i64,
        parent_start: usize,
        parent_count: u8,
    };

    nodes: []Node,
    parents: []u32,
    oid_to_index: std.AutoHashMapUnmanaged(Oid, u32),

    pub fn build(repo: Repo, tip: Oid) !CommitGraph {
        var oid_to_index: std.AutoHashMapUnmanaged(Oid, u32) = .empty;
        errdefer oid_to_index.deinit(repo.allocator);
        var nodes: std.ArrayList(Node) = .empty;
        errdefer nodes.deinit(repo.allocator);
        var parent_oids: std.ArrayList(Oid) = .empty;
        defer parent_oids.deinit(repo.allocator);

        var header: CommitHeader = undefined;
        const first_oid = try peelCommitHeader(repo, tip, &header);
        var first_loaded = true;

        try oid_to_index.put(repo.allocator, first_oid, 0);
        try nodes.append(repo.allocator, .{
            .oid = first_oid,
            .committer_time = 0,
            .parent_start = 0,
            .parent_count = 0,
        });

        var cursor: usize = 0;
        while (cursor < nodes.items.len) : (cursor += 1) {
            const oid = nodes.items[cursor].oid;
            if (first_loaded) {
                first_loaded = false;
            } else {
                try loadCommitHeader(repo, oid, &header);
            }

            const p_start = parent_oids.items.len;
            const p_count = std.math.cast(u8, header.parent_count) orelse return error.TooManyParents;
            nodes.items[cursor].committer_time = header.committer_time;
            nodes.items[cursor].parent_start = p_start;
            nodes.items[cursor].parent_count = p_count;

            for (header.parents[0..header.parent_count]) |parent| {
                try parent_oids.append(repo.allocator, parent);
                const gop = try oid_to_index.getOrPut(repo.allocator, parent);
                if (gop.found_existing) continue;
                if (nodes.items.len >= max_commits) return error.TooManyCommits;
                const new_idx = std.math.cast(u32, nodes.items.len) orelse return error.TooManyCommits;
                gop.value_ptr.* = new_idx;
                try nodes.append(repo.allocator, .{
                    .oid = parent,
                    .committer_time = 0,
                    .parent_start = 0,
                    .parent_count = 0,
                });
            }
        }

        const parents = try repo.allocator.alloc(u32, parent_oids.items.len);
        errdefer repo.allocator.free(parents);
        for (parent_oids.items, 0..) |p_oid, i| {
            parents[i] = oid_to_index.get(p_oid) orelse return error.InvalidCommit;
        }
        const owned_nodes = try nodes.toOwnedSlice(repo.allocator);
        return .{
            .nodes = owned_nodes,
            .parents = parents,
            .oid_to_index = oid_to_index,
        };
    }

    pub fn deinit(self: *CommitGraph, allocator: std.mem.Allocator) void {
        allocator.free(self.nodes);
        allocator.free(self.parents);
        self.oid_to_index.deinit(allocator);
    }

    pub fn indexOf(self: *const CommitGraph, oid: Oid) ?u32 {
        return self.oid_to_index.get(oid);
    }

    pub fn contains(self: *const CommitGraph, oid: Oid) bool {
        return self.oid_to_index.contains(oid);
    }

    /// Returns the number of commits in this graph not reachable from `ancestor_oid`,
    /// or `null` if `ancestor_oid` is not in this graph.
    pub fn distanceFrom(self: *const CommitGraph, allocator: std.mem.Allocator, ancestor_oid: Oid) !?usize {
        const start_idx = self.oid_to_index.get(ancestor_oid) orelse return null;
        if (start_idx == 0) return 0;

        const visited = try allocator.alloc(bool, self.nodes.len);
        defer allocator.free(visited);
        @memset(visited, false);

        var queue = try std.ArrayList(u32).initCapacity(allocator, @min(self.nodes.len, 256));
        defer queue.deinit(allocator);

        visited[start_idx] = true;
        try queue.append(allocator, start_idx);

        var cursor: usize = 0;
        while (cursor < queue.items.len) : (cursor += 1) {
            const idx = queue.items[cursor];
            const node = self.nodes[idx];
            const p_slice = self.parents[node.parent_start..][0..node.parent_count];
            for (p_slice) |p_idx| {
                if (visited[p_idx]) continue;
                visited[p_idx] = true;
                try queue.append(allocator, p_idx);
            }
        }
        return self.nodes.len - queue.items.len;
    }

    /// Returns an owned boolean slice of length `self.nodes.len` where `result[i]` is true
    /// iff `start_oid` is an ancestor of `self.nodes[i]`. Caller frees with `allocator`.
    pub fn descendantsOf(self: *const CommitGraph, allocator: std.mem.Allocator, start_oid: Oid) ![]bool {
        const result = try allocator.alloc(bool, self.nodes.len);
        errdefer allocator.free(result);
        @memset(result, false);

        const start_idx = self.oid_to_index.get(start_oid) orelse return result;

        // Build reverse adjacency list (parent -> children) in CSR layout.
        const child_counts = try allocator.alloc(usize, self.nodes.len);
        defer allocator.free(child_counts);
        @memset(child_counts, 0);
        for (self.parents) |p_idx| {
            child_counts[p_idx] += 1;
        }

        const offsets = try allocator.alloc(usize, self.nodes.len + 1);
        defer allocator.free(offsets);
        var total: usize = 0;
        for (child_counts, 0..) |count, i| {
            offsets[i] = total;
            total += count;
        }
        offsets[self.nodes.len] = total;

        const children = try allocator.alloc(u32, total);
        defer allocator.free(children);
        const write_pos = try allocator.alloc(usize, self.nodes.len);
        defer allocator.free(write_pos);
        @memcpy(write_pos, offsets[0..self.nodes.len]);

        for (self.nodes, 0..) |node, child_i| {
            const child_idx = std.math.cast(u32, child_i) orelse return error.TooManyCommits;
            const p_slice = self.parents[node.parent_start..][0..node.parent_count];
            for (p_slice) |p_idx| {
                children[write_pos[p_idx]] = child_idx;
                write_pos[p_idx] += 1;
            }
        }

        var queue = try std.ArrayList(u32).initCapacity(allocator, @min(self.nodes.len, 256));
        defer queue.deinit(allocator);
        result[start_idx] = true;
        try queue.append(allocator, start_idx);

        var cursor: usize = 0;
        while (cursor < queue.items.len) : (cursor += 1) {
            const idx = queue.items[cursor];
            const c_slice = children[offsets[idx]..offsets[idx + 1]];
            for (c_slice) |c_idx| {
                if (result[c_idx]) continue;
                result[c_idx] = true;
                try queue.append(allocator, c_idx);
            }
        }
        return result;
    }
};

test "commit parser validates parent fields and borrows metadata" {
    _ = &resolveRev;
    const parsed = try parseCommit("tree 0000000000000000000000000000000000000000\nauthor Test <test@example.invalid> 100 -0700\ncommitter Test <test@example.invalid> 123 +0000\n\nsubject\n\nbody\n");
    try std.testing.expectEqualStrings("Test", parsed.author);
    try std.testing.expectEqual(@as(i64, 100), parsed.author_time);
    try std.testing.expectEqualStrings("-0700", parsed.author_tz);
    try std.testing.expectEqual(@as(i64, 123), parsed.timestamp);
    try std.testing.expectEqualStrings("subject\n\nbody\n", parsed.message);
    try std.testing.expectError(error.InvalidCommit, parseCommit("author broken\n\nmessage"));
    try std.testing.expectError(error.InvalidCommit, parseCommit("tree 0000000000000000000000000000000000000000\nauthor Test <test@example.invalid> 100 UTC\ncommitter Test <test@example.invalid> 123 +0000\n\nsubject\n"));
}

test "a shallow boundary commit has no parents" {
    const boundary: Oid = @splat(0x11);
    const newer: Oid = @splat(0x22);
    const data = "tree 1111111111111111111111111111111111111111\n" ++
        "parent 3333333333333333333333333333333333333333\n" ++
        "author Test <test@example.invalid> 100 +0000\n" ++
        "committer Test <test@example.invalid> 456 +0000\n\nsubject\n";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, ".git");
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/HEAD", .data = "ref: refs/heads/main\n" });
    // Out of order: the lookup needs sorted commits.
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/shallow", .data = "ffffffffffffffffffffffffffffffffffffffff\n1111111111111111111111111111111111111111\n" });
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(io, &path_buf);
    const repo = try Repo.open(std.testing.allocator, io, path_buf[0..path_len]);
    defer repo.close();
    try std.testing.expect(repo.cg == null);
    try std.testing.expectEqual(@as(usize, 0), (try parseCommitOf(repo, boundary, data)).parent_count);
    try std.testing.expectEqual(@as(usize, 1), (try parseCommitOf(repo, newer, data)).parent_count);
    var header: CommitHeader = undefined;
    try parseHeaderOf(repo, boundary, data, &header);
    try std.testing.expectEqual(@as(usize, 0), header.parent_count);
    try parseHeaderOf(repo, newer, data, &header);
    try std.testing.expectEqual(@as(usize, 1), header.parent_count);
}

test "parseCommitHeader extracts tree, parents, and committer_time without scanning body" {
    var header: CommitHeader = undefined;
    try parseCommitHeader(
        "tree 1111111111111111111111111111111111111111\n" ++
            "parent 2222222222222222222222222222222222222222\n" ++
            "parent 3333333333333333333333333333333333333333\n" ++
            "author Test <test@example.invalid> 100 +0000\n" ++
            "committer Test <test@example.invalid> 456 +0000\n\n" ++
            "tree invalid_in_body\ncommitter broken\n",
        &header,
    );
    try std.testing.expectEqual(@as(usize, 2), header.parent_count);
    try std.testing.expectEqual(@as(i64, 456), header.committer_time);
    try std.testing.expectEqual(try objects.parseOid("1111111111111111111111111111111111111111"), header.tree);
    try std.testing.expectEqual(try objects.parseOid("2222222222222222222222222222222222222222"), header.parents[0]);
    try std.testing.expectEqual(try objects.parseOid("3333333333333333333333333333333333333333"), header.parents[1]);
    try std.testing.expectError(error.InvalidCommit, parseCommitHeader("tree 1111111111111111111111111111111111111111\n", &header));
}

test "CommitGraph computes distanceFrom and descendantsOf on a diamond DAG" {
    _ = &CommitGraph.build;
    const allocator = std.testing.allocator;
    const oid0: Oid = @splat(0);
    const oid1: Oid = @splat(1);
    const oid2: Oid = @splat(2);
    const oid3: Oid = @splat(3);
    const missing: Oid = @splat(9);

    // Diamond: 0 (tip) -> 1, 2; 1 -> 3; 2 -> 3 (root)
    var cg: CommitGraph = .{ .nodes = &.{}, .parents = &.{}, .oid_to_index = .empty };
    defer cg.deinit(allocator);

    cg.nodes = try allocator.alloc(CommitGraph.Node, 4);
    cg.nodes[0] = .{ .oid = oid0, .committer_time = 40, .parent_start = 0, .parent_count = 2 };
    cg.nodes[1] = .{ .oid = oid1, .committer_time = 30, .parent_start = 2, .parent_count = 1 };
    cg.nodes[2] = .{ .oid = oid2, .committer_time = 20, .parent_start = 3, .parent_count = 1 };
    cg.nodes[3] = .{ .oid = oid3, .committer_time = 10, .parent_start = 4, .parent_count = 0 };

    cg.parents = try allocator.alloc(u32, 4);
    cg.parents[0] = 1;
    cg.parents[1] = 2;
    cg.parents[2] = 3;
    cg.parents[3] = 3;

    try cg.oid_to_index.put(allocator, oid0, 0);
    try cg.oid_to_index.put(allocator, oid1, 1);
    try cg.oid_to_index.put(allocator, oid2, 2);
    try cg.oid_to_index.put(allocator, oid3, 3);

    try std.testing.expect(cg.contains(oid3));
    try std.testing.expect(!cg.contains(missing));
    try std.testing.expectEqual(@as(?u32, 2), cg.indexOf(oid2));
    try std.testing.expectEqual(@as(?usize, 0), try cg.distanceFrom(allocator, oid0));
    try std.testing.expectEqual(@as(?usize, 2), try cg.distanceFrom(allocator, oid1));
    try std.testing.expectEqual(@as(?usize, 3), try cg.distanceFrom(allocator, oid3));
    try std.testing.expectEqual(@as(?usize, null), try cg.distanceFrom(allocator, missing));

    const desc1 = try cg.descendantsOf(allocator, oid1);
    defer allocator.free(desc1);
    try std.testing.expect(desc1[0]);
    try std.testing.expect(desc1[1]);
    try std.testing.expect(!desc1[2]);
    try std.testing.expect(!desc1[3]);

    const desc3 = try cg.descendantsOf(allocator, oid3);
    defer allocator.free(desc3);
    for (desc3) |v| try std.testing.expect(v);
}

fn storeTestCommit(repo: Repo, parents: []const Oid, time: i64, msg: []const u8) !Oid {
    var out: std.Io.Writer.Allocating = .init(repo.allocator);
    defer out.deinit();
    try out.writer.writeAll("tree 4b825dc642cb6eb9a060e54bf8d69288fbee4904\n");
    for (parents) |p| {
        try out.writer.print("parent {s}\n", .{objects.formatOid(p)});
    }
    try out.writer.print("author Test <test@example.invalid> {d} +0000\n", .{time});
    try out.writer.print("committer Test <test@example.invalid> {d} +0000\n\n{s}\n", .{ time, msg });
    return repo.storeObject(.commit, out.written());
}

test "mergeBase finds lowest common ancestor, handles criss-cross and disjoint histories" {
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

    const root = try storeTestCommit(repo, &.{}, 100, "root");
    const base = try storeTestCommit(repo, &.{root}, 200, "base");
    const left = try storeTestCommit(repo, &.{base}, 300, "left");
    const right = try storeTestCommit(repo, &.{base}, 400, "right");
    const other_root = try storeTestCommit(repo, &.{}, 500, "other");

    try std.testing.expectEqual(@as(?Oid, left), try mergeBase(repo, left, left));
    try std.testing.expectEqual(@as(?Oid, base), try mergeBase(repo, left, right));
    try std.testing.expectEqual(@as(?Oid, base), try mergeBase(repo, base, left));
    try std.testing.expectEqual(@as(?Oid, null), try mergeBase(repo, left, other_root));

    // Criss-cross merge: m1 and m2 both have parents (left, right); newest common ancestor is right (400 > 300).
    const m1 = try storeTestCommit(repo, &.{ left, right }, 600, "m1");
    const m2 = try storeTestCommit(repo, &.{ right, left }, 650, "m2");
    try std.testing.expectEqual(@as(?Oid, right), try mergeBase(repo, m1, m2));

    // Ancestor/descendant early-exit in both directions even with an older merged side branch.
    const old_side = try storeTestCommit(repo, &.{root}, 150, "old_side");
    const tip = try storeTestCommit(repo, &.{ right, old_side }, 700, "tip");
    try std.testing.expectEqual(@as(?Oid, right), try mergeBase(repo, tip, right));
    try std.testing.expectEqual(@as(?Oid, right), try mergeBase(repo, right, tip));

    // aheadBehind on ancestor/descendant (with merged side branch) and diverged branches.
    const ab_tip_right = try aheadBehind(repo, tip, right);
    try std.testing.expectEqual(@as(usize, 2), ab_tip_right.ahead);
    try std.testing.expectEqual(@as(usize, 0), ab_tip_right.behind);

    const ab_right_tip = try aheadBehind(repo, right, tip);
    try std.testing.expectEqual(@as(usize, 0), ab_right_tip.ahead);
    try std.testing.expectEqual(@as(usize, 2), ab_right_tip.behind);

    const ab_diverged = try aheadBehind(repo, left, right);
    try std.testing.expectEqual(@as(usize, 1), ab_diverged.ahead);
    try std.testing.expectEqual(@as(usize, 1), ab_diverged.behind);
}

fn writeSyntheticCommitGraph(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    rel_path: []const u8,
    oids: []const Oid,
    p1s: []const u32,
    p2s: []const u32,
    gens: []const u32,
    times: []const u64,
) !void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    const table_end: u64 = 8 + (4 * 12);
    const oidf_off = table_end;
    const oidl_off = oidf_off + 1024;
    const cdat_off = oidl_off + (@as(u64, oids.len) * 20);
    const end_off = cdat_off + (@as(u64, oids.len) * 36);

    try out.writer.writeAll("CGPH");
    try out.writer.writeByte(1);
    try out.writer.writeByte(1);
    try out.writer.writeByte(3);
    try out.writer.writeByte(0);

    try out.writer.writeAll("OIDF");
    try out.writer.writeInt(u64, oidf_off, .big);
    try out.writer.writeAll("OIDL");
    try out.writer.writeInt(u64, oidl_off, .big);
    try out.writer.writeAll("CDAT");
    try out.writer.writeInt(u64, cdat_off, .big);
    try out.writer.writeAll(&.{ 0, 0, 0, 0 });
    try out.writer.writeInt(u64, end_off, .big);

    var fanout: [256]u32 = @splat(0);
    for (oids) |oid| {
        for (oid[0]..256) |b| {
            fanout[b] += 1;
        }
    }
    for (fanout) |count| {
        try out.writer.writeInt(u32, count, .big);
    }
    for (oids) |oid| {
        try out.writer.writeAll(&oid);
    }
    const zero_tree: Oid = @splat(0xaa);
    for (0..oids.len) |i| {
        try out.writer.writeAll(&zero_tree);
        try out.writer.writeInt(u32, p1s[i], .big);
        try out.writer.writeInt(u32, p2s[i], .big);
        const packed_gen_time: u64 = (@as(u64, gens[i]) << 34) | (times[i] & 0x3ffffffff);
        try out.writer.writeInt(u64, packed_gen_time, .big);
    }

    var sha = std.crypto.hash.Sha1.init(.{});
    sha.update(out.written());
    const digest = sha.finalResult();
    try out.writer.writeAll(&digest);

    try dir.writeFile(io, .{ .sub_path = rel_path, .data = out.written() });
}

test "commit-graph u32 fast paths for aheadBehind, mergeBase, contains, and resolveRev" {
    const pack = @import("pack.zig");
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".git/objects/info");

    // 0: root (t=100, gen=1)
    // 1: base -> 0 (t=200, gen=2)
    // 2: left -> 1 (t=300, gen=3)
    // 3: right -> 1 (t=400, gen=3)
    // 4: other_root (t=500, gen=1)
    // 5: m1 -> (2, 3) (t=600, gen=4)
    // 6: m2 -> (3, 2) (t=650, gen=4)
    // 7: old_side -> 0 (t=150, gen=2)
    // 8: tip -> (3, 7) (t=700, gen=4)
    const none: u32 = 0x70000000;
    const oids: [9]Oid = .{
        .{ 0x10, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
        .{ 0x20, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 },
        .{ 0x30, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2 },
        .{ 0x40, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3 },
        .{ 0x50, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 4 },
        .{ 0x60, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 5 },
        .{ 0x70, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 6 },
        .{ 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 7 },
        .{ 0x90, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 8 },
    };

    try writeSyntheticCommitGraph(
        allocator,
        io,
        tmp.dir,
        ".git/objects/info/commit-graph",
        &oids,
        &.{ none, 0, 1, 1, none, 2, 3, 0, 3 },
        &.{ none, none, none, none, none, 3, 2, none, 7 },
        &.{ 1, 2, 3, 3, 1, 4, 4, 2, 4 },
        &.{ 100, 200, 300, 400, 500, 600, 650, 150, 700 },
    );

    // Write HEAD pointing to tip (oid 8) so resolveRev can resolve "HEAD~N" / "HEAD^2".
    const tip_hex = objects.formatOid(oids[8]);
    var head_buf: [41]u8 = undefined;
    const head_line = try std.mem.print(&head_buf, "{s}\n", .{tip_hex});
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/HEAD", .data = head_line });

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
    const cg = try allocator.create(commit_graph.Chain);
    cg.* = .init;
    defer {
        cg.deinit(allocator, io);
        allocator.destroy(cg);
    }

    const repo: Repo = .{
        .allocator = allocator,
        .io = io,
        .dir = dir,
        .git = git,
        .common = common,
        .packs = packs,
        .cg = cg,
    };

    // Note: no loose objects exist on disk, so every call below MUST succeed via the commit-graph fast path.
    try std.testing.expectEqual(@as(?Oid, oids[2]), try mergeBase(repo, oids[2], oids[2]));
    try std.testing.expectEqual(@as(?Oid, oids[1]), try mergeBase(repo, oids[2], oids[3]));
    try std.testing.expectEqual(@as(?Oid, oids[1]), try mergeBase(repo, oids[1], oids[2]));
    try std.testing.expectEqual(@as(?Oid, null), try mergeBase(repo, oids[2], oids[4]));
    try std.testing.expectEqual(@as(?Oid, oids[3]), try mergeBase(repo, oids[5], oids[6]));
    try std.testing.expectEqual(@as(?Oid, oids[3]), try mergeBase(repo, oids[8], oids[3]));
    try std.testing.expectEqual(@as(?Oid, oids[3]), try mergeBase(repo, oids[3], oids[8]));

    const ab_tip_right = try aheadBehind(repo, oids[8], oids[3]);
    try std.testing.expectEqual(@as(usize, 2), ab_tip_right.ahead);
    try std.testing.expectEqual(@as(usize, 0), ab_tip_right.behind);

    const ab_right_tip = try aheadBehind(repo, oids[3], oids[8]);
    try std.testing.expectEqual(@as(usize, 0), ab_right_tip.ahead);
    try std.testing.expectEqual(@as(usize, 2), ab_right_tip.behind);

    const ab_div = try aheadBehind(repo, oids[2], oids[3]);
    try std.testing.expectEqual(@as(usize, 1), ab_div.ahead);
    try std.testing.expectEqual(@as(usize, 1), ab_div.behind);

    try std.testing.expect(try contains(repo, oids[0], oids[8]));
    try std.testing.expect(try contains(repo, oids[7], oids[8]));
    try std.testing.expect(!try contains(repo, oids[2], oids[8]));
    try std.testing.expect(!try contains(repo, oids[8], oids[0]));
    try std.testing.expect(!try contains(repo, oids[4], oids[8]));

    try std.testing.expectEqual(oids[3], try resolveRev(repo, "HEAD~1"));
    try std.testing.expectEqual(oids[1], try resolveRev(repo, "HEAD~2"));
    try std.testing.expectEqual(oids[0], try resolveRev(repo, "HEAD~3"));
    try std.testing.expectEqual(oids[7], try resolveRev(repo, "HEAD^2"));
    try std.testing.expectEqual(oids[0], try resolveRev(repo, "HEAD^2~1"));
    try std.testing.expectEqual(oids[8], try resolveRev(repo, "HEAD~0"));
}

test "generation-ordered aheadBehindFast and mergeBaseFast handle clock skew and gen=0 fallback" {
    const pack = @import("pack.zig");
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const none: u32 = 0x70000000;
    const oids: [5]Oid = .{
        .{ 0x10, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
        .{ 0x20, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 },
        .{ 0x30, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2 },
        .{ 0x40, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3 },
        .{ 0x50, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 4 },
    };

    // Case 1: severe timestamp clock skew (children have older timestamps than ancestors),
    // valid strictly increasing generation numbers: 0 (root) <- 1 (base) <- 2 (left) <- 4 (tip), 1 <- 3 (right).
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io, ".git/objects/info");

        try writeSyntheticCommitGraph(
            allocator,
            io,
            tmp.dir,
            ".git/objects/info/commit-graph",
            &oids,
            &.{ none, 0, 1, 1, 2 },
            &.{ none, none, none, none, none },
            &.{ 1, 2, 3, 3, 4 },
            &.{ 5000, 4000, 100, 3000, 50 },
        );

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
        const cg = try allocator.create(commit_graph.Chain);
        cg.* = .init;
        defer {
            cg.deinit(allocator, io);
            allocator.destroy(cg);
        }
        const repo: Repo = .{
            .allocator = allocator,
            .io = io,
            .dir = dir,
            .git = git,
            .common = common,
            .packs = packs,
            .cg = cg,
        };

        const ab = try aheadBehind(repo, oids[4], oids[3]);
        try std.testing.expectEqual(@as(usize, 2), ab.ahead);
        try std.testing.expectEqual(@as(usize, 1), ab.behind);
        const ab_anc = try aheadBehind(repo, oids[4], oids[1]);
        try std.testing.expectEqual(@as(usize, 2), ab_anc.ahead);
        try std.testing.expectEqual(@as(usize, 0), ab_anc.behind);
        try std.testing.expectEqual(@as(?Oid, oids[1]), try mergeBase(repo, oids[4], oids[3]));
        try std.testing.expectEqual(@as(?Oid, oids[1]), try mergeBase(repo, oids[4], oids[1]));
    }

    // Case 2: generation == 0 encountered mid-walk falls back cleanly to timestamp-ordered walk.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io, ".git/objects/info");

        try writeSyntheticCommitGraph(
            allocator,
            io,
            tmp.dir,
            ".git/objects/info/commit-graph",
            &oids,
            &.{ none, 0, 1, 1, 2 },
            &.{ none, none, none, none, none },
            &.{ 0, 0, 0, 3, 4 },
            &.{ 100, 200, 300, 350, 400 },
        );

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
        const cg = try allocator.create(commit_graph.Chain);
        cg.* = .init;
        defer {
            cg.deinit(allocator, io);
            allocator.destroy(cg);
        }
        const repo: Repo = .{
            .allocator = allocator,
            .io = io,
            .dir = dir,
            .git = git,
            .common = common,
            .packs = packs,
            .cg = cg,
        };

        const ab = try aheadBehind(repo, oids[4], oids[3]);
        try std.testing.expectEqual(@as(usize, 2), ab.ahead);
        try std.testing.expectEqual(@as(usize, 1), ab.behind);
        try std.testing.expectEqual(@as(?Oid, oids[1]), try mergeBase(repo, oids[4], oids[3]));
    }
}
