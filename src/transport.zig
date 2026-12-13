// SPDX-License-Identifier: GPL-3.0-only
//! Git smart HTTP v0 transport with certificate verification through std.http.
const std = @import("std");
const config_file = @import("config.zig");
const Repo = @import("Repo.zig");
const objects = @import("objects.zig");
const pack = @import("pack.zig");
const zlib = @import("zlib.zig");

const max_advertisement_bytes: usize = 8 * 1024 * 1024;
const max_packets: usize = 1000000;
const max_delta_depth: usize = 64;
const none_idx: u32 = std.math.maxInt(u32);
pub const Ref = struct { oid: objects.Oid, name: []const u8 };

const PackRecord = struct {
    offset: usize,
    kind: u8,
    object_kind: ?objects.Kind,
    start: usize,
    length: usize,
    size: usize,
    base_offset: ?usize,
    base_oid: ?objects.Oid,
    oid: ?objects.Oid,
    crc: u32,
};

const PacketReader = struct {
    bytes: []const u8,
    offset: usize,

    pub fn next(self: *PacketReader) !?[]const u8 {
        if (self.offset == self.bytes.len) return null;
        if (self.offset > self.bytes.len or self.bytes.len - self.offset < 4) return error.TruncatedPacket;
        const length = try std.fmt.parseInt(u16, self.bytes[self.offset..][0..4], 16);
        self.offset += 4;
        if (length == 0) return "";
        if (length < 4 or length - 4 > self.bytes.len - self.offset) return error.InvalidPacket;
        const result = self.bytes[self.offset..][0 .. length - 4];
        self.offset += length - 4;
        return result;
    }
};

fn packet(writer: *std.Io.Writer, bytes: []const u8) !void {
    if (bytes.len > 65516) return error.PacketTooLarge;
    const length = std.math.cast(u16, bytes.len + 4) orelse return error.PacketTooLarge;
    try writer.print("{x:0>4}", .{length});
    try writer.writeAll(bytes);
}

/// Caller frees the returned body.
fn request(client: *std.http.Client, allocator: std.mem.Allocator, url: []const u8, payload: ?[]u8, limit: usize) ![]u8 {
    const uri = try std.Uri.parse(url);
    if (!std.mem.eql(u8, uri.scheme, "https") and !std.mem.eql(u8, uri.scheme, "http")) return error.UnsupportedTransport;
    if (uri.user != null or uri.password != null) return error.UnsupportedCredentials;
    var req = try client.request(if (payload == null) .GET else .POST, uri, .{
        .keep_alive = true,
        .headers = .{ .content_type = .{ .override = "application/x-git-upload-pack-request" } },
    });
    defer req.deinit();
    if (payload) |body| try req.sendBodyComplete(body) else try req.sendBodiless();
    var header_buf: [8192]u8 = undefined;
    var response = try req.receiveHead(&header_buf);
    if (response.head.status != .ok) return error.HttpStatus;
    var read_buf: [16384]u8 = undefined;
    return response.reader(&read_buf).allocRemaining(allocator, .limited(limit));
}

/// Result names borrow bytes; caller frees the result slice.
fn advertisement(allocator: std.mem.Allocator, bytes: []const u8) ![]Ref {
    var reader: PacketReader = .{ .bytes = bytes, .offset = 0 };
    var refs: std.ArrayList(Ref) = .empty;
    errdefer refs.deinit(allocator);
    for (0..max_packets) |_| {
        var line = try reader.next() orelse return refs.toOwnedSlice(allocator);
        if (line.len == 0 or std.mem.startsWith(u8, line, "# service=")) continue;
        if (std.mem.findScalar(u8, line, 0)) |zero| line = line[0..zero];
        line = std.mem.trimEnd(u8, line, "\n");
        if (line.len < 42 or line[40] != ' ') return error.InvalidAdvertisement;
        const name = line[41..];
        if (std.mem.endsWith(u8, name, "^{}")) {
            if (!Repo.validRef(name[0 .. name.len - 3])) return error.InvalidAdvertisement;
            continue;
        }
        if (!std.mem.eql(u8, name, "HEAD") and !Repo.validRef(name)) return error.InvalidAdvertisement;
        if (!std.mem.eql(u8, name, "HEAD") and !std.mem.startsWith(u8, name, "refs/")) return error.InvalidAdvertisement;
        if (refs.items.len >= Repo.max_refs) return error.TooManyRefs;
        const oid = try objects.parseOid(line[0..40]);
        try refs.append(allocator, .{ .oid = oid, .name = name });
    }
    return error.TooManyPackets;
}

/// Fetches a complete pack, stores verified objects, and then updates remote refs.
pub fn fetch(repo: Repo, url: []const u8, remote: []const u8, prune: bool) !void {
    if (!Repo.validPath(remote) or std.mem.findScalar(u8, remote, '/') != null) return error.InvalidRemote;
    const base = std.mem.trimEnd(u8, url, "/");
    var client: std.http.Client = .{ .allocator = repo.allocator, .io = repo.io };
    defer client.deinit();
    const advertise_url = try repo.allocator.print("{s}/info/refs?service=git-upload-pack", .{base});
    defer repo.allocator.free(advertise_url);
    const bytes = try request(&client, repo.allocator, advertise_url, null, max_advertisement_bytes);
    defer repo.allocator.free(bytes);
    const refs = try advertisement(repo.allocator, bytes);
    defer repo.allocator.free(refs);
    var wanted: std.ArrayList(objects.Oid) = .empty;
    defer wanted.deinit(repo.allocator);
    for (refs) |ref| {
        if (!std.mem.startsWith(u8, ref.name, "refs/heads/") and !std.mem.startsWith(u8, ref.name, "refs/tags/")) continue;
        if (try repo.hasObject(ref.oid)) continue;
        try wanted.append(repo.allocator, ref.oid);
    }
    if (wanted.items.len > 0) {
        const config = try repo.read("config");
        defer repo.allocator.free(config);
        const section = try repo.allocator.print("remote \"{s}\"", .{remote});
        defer repo.allocator.free(section);
        const filter = config_file.value(config, section, "partialclonefilter");
        const filtered = if (filter) |value| std.mem.eql(u8, value, "blob:none") else false;
        try download(&client, repo, base, wanted.items, bytes, filtered, true);
    }
    for (refs) |ref| {
        const path = if (std.mem.startsWith(u8, ref.name, "refs/heads/"))
            try repo.allocator.print("refs/remotes/{s}/{s}", .{ remote, ref.name[11..] })
        else if (std.mem.startsWith(u8, ref.name, "refs/tags/"))
            try repo.allocator.dupe(u8, ref.name)
        else
            continue;
        defer repo.allocator.free(path);
        if (!try repo.hasObject(ref.oid)) return error.UnknownObject;
        var line_buf: [41]u8 = undefined;
        try repo.write(path, try std.mem.print(&line_buf, "{s}\n", .{objects.formatOid(ref.oid)}));
    }
    if (prune) {
        var remote_heads: std.StringHashMapUnmanaged(void) = .empty;
        defer remote_heads.deinit(repo.allocator);
        const cap = std.math.cast(u32, refs.len) orelse return error.TooManyRefs;
        try remote_heads.ensureTotalCapacity(repo.allocator, cap);
        for (refs) |ref| {
            if (std.mem.startsWith(u8, ref.name, "refs/heads/")) {
                remote_heads.putAssumeCapacity(ref.name[11..], {});
            }
        }
        const local_refs = try repo.refs();
        defer repo.freeRefs(local_refs);
        const prefix = try repo.allocator.print("refs/remotes/{s}/", .{remote});
        defer repo.allocator.free(prefix);
        for (local_refs) |local| {
            if (!std.mem.startsWith(u8, local.name, prefix) or std.mem.endsWith(u8, local.name, "/HEAD")) continue;
            if (!remote_heads.contains(local.name[prefix.len..])) try repo.deleteRef(local.name);
        }
    }
}

fn inflatePackSlice(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    start: usize,
    length: usize,
    expected_size: usize,
) ![]u8 {
    if (start > bytes.len or length > bytes.len - start) return error.TruncatedPack;
    if (expected_size > objects.max_object_bytes) return error.ObjectTooLarge;
    const buf = try allocator.alloc(u8, expected_size);
    errdefer allocator.free(buf);
    const consumed = zlib.inflateExact(bytes[start..][0..length], buf) catch return error.InvalidPack;
    if (consumed != length) return error.InvalidPack;
    return buf;
}

fn resolveDeltaSubtree(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    records: []PackRecord,
    first_child: []const u32,
    next_sibling: []const u32,
    oid_map: *std.AutoHashMapUnmanaged(objects.Oid, u32),
    root_kind: objects.Kind,
    root_data: []const u8,
    root_first_child: u32,
) !void {
    const Frame = struct {
        kind: objects.Kind,
        data: []const u8,
        owned: ?[]u8,
        next_child: u32,
    };
    var stack: [max_delta_depth + 1]Frame = undefined;
    var sp: usize = 0;
    defer {
        for (stack[0..sp]) |frame| {
            if (frame.owned) |buf| allocator.free(buf);
        }
    }
    stack[0] = .{
        .kind = root_kind,
        .data = root_data,
        .owned = null,
        .next_child = root_first_child,
    };
    sp = 1;
    const max_steps = try std.math.add(usize, try std.math.mul(usize, records.len, 2), 2);
    for (0..max_steps) |_| {
        if (sp == 0) return;
        const top = &stack[sp - 1];
        if (top.next_child == none_idx) {
            if (top.owned) |buf| allocator.free(buf);
            sp -= 1;
            continue;
        }
        const child_idx_u32 = top.next_child;
        const child_idx: usize = child_idx_u32;
        if (child_idx >= records.len) return error.InvalidPack;
        top.next_child = next_sibling[child_idx];
        if (sp >= stack.len) return error.DeltaChainTooDeep;
        const rec = &records[child_idx];
        const delta = try inflatePackSlice(allocator, bytes, rec.start, rec.length, rec.size);
        defer allocator.free(delta);
        const child_data = try objects.applyDelta(allocator, top.data, delta);
        errdefer allocator.free(child_data);
        const child_oid = try objects.hash(top.kind, child_data);
        rec.oid = child_oid;
        rec.object_kind = top.kind;
        try oid_map.put(allocator, child_oid, child_idx_u32);
        if (first_child[child_idx] != none_idx) {
            stack[sp] = .{
                .kind = top.kind,
                .data = child_data,
                .owned = child_data,
                .next_child = first_child[child_idx],
            };
            sp += 1;
        } else {
            allocator.free(child_data);
        }
    }
    return error.DeltaChainTooDeep;
}

/// Caller frees returned object.data.
fn reconstructInPack(
    repo: Repo,
    bytes: []const u8,
    records: []const PackRecord,
    offset_map: *const std.AutoHashMapUnmanaged(usize, u32),
    oid_map: *const std.AutoHashMapUnmanaged(objects.Oid, u32),
    start_idx: usize,
) !pack.Object {
    var chain: [max_delta_depth][]u8 = undefined;
    var depth: usize = 0;
    defer for (chain[0..depth]) |delta| repo.allocator.free(delta);
    var cur_idx = start_idx;
    for (0..max_delta_depth) |_| {
        if (cur_idx >= records.len) return error.InvalidPack;
        const rec = records[cur_idx];
        if (rec.kind >= 1 and rec.kind <= 4) {
            const obj_kind = rec.object_kind orelse return error.InvalidPack;
            const Owned = struct { data: []u8 };
            var payload: Owned = .{ .data = try inflatePackSlice(repo.allocator, bytes, rec.start, rec.length, rec.size) };
            errdefer repo.allocator.free(payload.data);
            while (depth > 0) {
                depth -= 1;
                const delta = chain[depth];
                defer repo.allocator.free(delta);
                const next = try objects.applyDelta(repo.allocator, payload.data, delta);
                repo.allocator.free(payload.data);
                payload.data = next;
            }
            return .{ .kind = obj_kind, .data = payload.data };
        }
        if (depth >= chain.len) return error.DeltaChainTooDeep;
        const delta = try inflatePackSlice(repo.allocator, bytes, rec.start, rec.length, rec.size);
        errdefer repo.allocator.free(delta);
        chain[depth] = delta;
        depth += 1;
        if (rec.base_offset) |base_off| {
            cur_idx = offset_map.get(base_off) orelse return error.MissingDeltaBase;
        } else if (rec.base_oid) |base_oid| {
            if (oid_map.get(base_oid)) |base_idx| {
                cur_idx = base_idx;
            } else {
                const ext = try repo.object(base_oid);
                const Owned = struct { data: []u8 };
                var payload: Owned = .{ .data = ext.data };
                errdefer repo.allocator.free(payload.data);
                while (depth > 0) {
                    depth -= 1;
                    const step_delta = chain[depth];
                    defer repo.allocator.free(step_delta);
                    const next = try objects.applyDelta(repo.allocator, payload.data, step_delta);
                    repo.allocator.free(payload.data);
                    payload.data = next;
                }
                return .{ .kind = ext.kind, .data = payload.data };
            }
        } else {
            return error.InvalidPack;
        }
    }
    return error.DeltaChainTooDeep;
}

fn importPack(repo: Repo, bytes: []const u8, promisor: bool) !void {
    if (bytes.len < 32 or !std.mem.eql(u8, bytes[0..4], "PACK")) return error.InvalidPack;
    const version = std.mem.readInt(u32, bytes[4..8], .big);
    if (version != 2 and version != 3) return error.InvalidPack;
    var digest: objects.Oid = undefined;
    std.crypto.hash.Sha1.hash(bytes[0 .. bytes.len - 20], &digest, .{});
    if (!std.mem.eql(u8, &digest, bytes[bytes.len - 20 ..])) return error.InvalidPackChecksum;
    const count = std.mem.readInt(u32, bytes[8..12], .big);
    if (count > pack.max_pack_objects) return error.TooManyObjects;
    const count_usize: usize = count;
    const records = try repo.allocator.alloc(PackRecord, count_usize);
    defer repo.allocator.free(records);
    var offset_map: std.AutoHashMapUnmanaged(usize, u32) = .empty;
    defer offset_map.deinit(repo.allocator);
    try offset_map.ensureTotalCapacity(repo.allocator, count);
    var oid_map: std.AutoHashMapUnmanaged(objects.Oid, u32) = .empty;
    defer oid_map.deinit(repo.allocator);
    try oid_map.ensureTotalCapacity(repo.allocator, count);
    const first_child = try repo.allocator.alloc(u32, count_usize);
    defer repo.allocator.free(first_child);
    @memset(first_child, none_idx);
    const next_sibling = try repo.allocator.alloc(u32, count_usize);
    defer repo.allocator.free(next_sibling);
    @memset(next_sibling, none_idx);

    var position: usize = 12;
    for (0..count_usize) |idx| {
        if (position >= bytes.len - 20) return error.TruncatedPack;
        const offset = position;
        var byte = bytes[position];
        position += 1;
        const kind: u8 = (byte >> 4) & 7;
        var size: u64 = byte & 15;
        var shift: usize = 4;
        while ((byte & 0x80) != 0) {
            if (position >= bytes.len - 20 or shift > 60) return error.InvalidPack;
            byte = bytes[position];
            position += 1;
            const amount = std.math.cast(u6, shift) orelse return error.Overflow;
            if (shift == 60 and (byte & 0x70) != 0) return error.Overflow;
            size |= @as(u64, byte & 0x7f) << amount;
            shift += 7;
        }
        if (size > objects.max_object_bytes) return error.ObjectTooLarge;
        const expected_size = std.math.cast(usize, size) orelse return error.Overflow;
        var base_offset: ?usize = null;
        var base_oid: ?objects.Oid = null;
        if (kind == 6) {
            if (position >= bytes.len - 20) return error.TruncatedPack;
            byte = bytes[position];
            position += 1;
            var distance: usize = byte & 0x7f;
            for (0..10) |_| {
                if ((byte & 0x80) == 0) break;
                if (position >= bytes.len - 20) return error.TruncatedPack;
                byte = bytes[position];
                position += 1;
                distance = try std.math.add(usize, try std.math.mul(usize, try std.math.add(usize, distance, 1), 128), byte & 0x7f);
            }
            if ((byte & 0x80) != 0 or distance == 0 or distance > offset - 12) return error.InvalidPack;
            base_offset = offset - distance;
        } else if (kind == 7) {
            if (position > bytes.len - 20 or bytes.len - 20 - position < 20) return error.TruncatedPack;
            base_oid = bytes[position..][0..20].*;
            position += 20;
        }
        const start = position;
        const inflated = try repo.allocator.alloc(u8, expected_size);
        defer repo.allocator.free(inflated);
        const consumed = zlib.inflateExact(bytes[position .. bytes.len - 20], inflated) catch return error.InvalidPack;
        position += consumed;
        const crc = std.hash.Crc32.hash(bytes[offset..position]);
        const idx_u32 = std.math.cast(u32, idx) orelse return error.TooManyObjects;
        const object_kind: ?objects.Kind = switch (kind) {
            1 => .commit,
            2 => .tree,
            3 => .blob,
            4 => .tag,
            6, 7 => null,
            else => return error.InvalidPack,
        };
        var oid: ?objects.Oid = null;
        if (object_kind) |resolved_kind| {
            const computed = try objects.hash(resolved_kind, inflated);
            oid = computed;
            oid_map.putAssumeCapacity(computed, idx_u32);
        } else if (base_offset) |base_off| {
            const base_idx = offset_map.get(base_off) orelse return error.MissingDeltaBase;
            next_sibling[idx] = first_child[base_idx];
            first_child[base_idx] = idx_u32;
        }
        offset_map.putAssumeCapacity(offset, idx_u32);
        records[idx] = .{
            .offset = offset,
            .kind = kind,
            .object_kind = object_kind,
            .start = start,
            .length = position - start,
            .size = expected_size,
            .base_offset = base_offset,
            .base_oid = base_oid,
            .oid = oid,
            .crc = crc,
        };
    }
    if (position != bytes.len - 20) return error.InvalidPack;

    // Link REF_DELTAs whose base is a non-delta base object in this pack.
    for (records, 0..) |rec, idx| {
        if (rec.kind != 7) continue;
        if (rec.base_oid) |base_oid| {
            if (oid_map.get(base_oid)) |base_idx| {
                const idx_u32 = std.math.cast(u32, idx) orelse return error.TooManyObjects;
                next_sibling[idx] = first_child[base_idx];
                first_child[base_idx] = idx_u32;
            }
        }
    }

    // Resolve all delta subtrees rooted at in-pack base objects.
    for (records, 0..) |rec, idx| {
        if (rec.kind == 6 or rec.kind == 7 or rec.object_kind == null or first_child[idx] == none_idx) continue;
        const base_kind = rec.object_kind orelse return error.InvalidPack;
        const base_data = try inflatePackSlice(repo.allocator, bytes, rec.start, rec.length, rec.size);
        defer repo.allocator.free(base_data);
        try resolveDeltaSubtree(
            repo.allocator,
            bytes,
            records,
            first_child,
            next_sibling,
            &oid_map,
            base_kind,
            base_data,
            first_child[idx],
        );
    }

    // Resolve any remaining REF_DELTAs (external thin-pack bases or delta-to-delta REF_DELTAs).
    for (0..max_delta_depth) |_| {
        var remaining: usize = 0;
        var progressed = false;
        for (records, 0..) |*rec, idx| {
            if (rec.oid != null) continue;
            if (rec.kind != 7) {
                remaining += 1;
                continue;
            }
            const base_oid = rec.base_oid orelse return error.InvalidPack;
            const base_object: pack.Object = if (oid_map.get(base_oid)) |base_idx|
                try reconstructInPack(repo, bytes, records, &offset_map, &oid_map, base_idx)
            else blk: {
                const obj = repo.object(base_oid) catch |err| switch (err) {
                    error.UnknownObject => {
                        remaining += 1;
                        continue;
                    },
                    else => return err,
                };
                break :blk .{ .kind = obj.kind, .data = obj.data };
            };
            defer repo.allocator.free(base_object.data);
            const delta = try inflatePackSlice(repo.allocator, bytes, rec.start, rec.length, rec.size);
            defer repo.allocator.free(delta);
            const data = try objects.applyDelta(repo.allocator, base_object.data, delta);
            defer repo.allocator.free(data);
            const oid = try objects.hash(base_object.kind, data);
            rec.oid = oid;
            rec.object_kind = base_object.kind;
            const idx_u32 = std.math.cast(u32, idx) orelse return error.TooManyObjects;
            oid_map.putAssumeCapacity(oid, idx_u32);
            if (first_child[idx] != none_idx) {
                try resolveDeltaSubtree(
                    repo.allocator,
                    bytes,
                    records,
                    first_child,
                    next_sibling,
                    &oid_map,
                    base_object.kind,
                    data,
                    first_child[idx],
                );
            }
            progressed = true;
        }
        if (remaining == 0) break;
        if (!progressed) return error.MissingDeltaBase;
    }

    const IndexEntry = struct { oid: objects.Oid, offset: u32, crc: u32 };
    const entries = try repo.allocator.alloc(IndexEntry, count_usize);
    defer repo.allocator.free(entries);
    var fanout: [256]u32 = @splat(0);
    for (records, entries) |record, *entry| {
        const oid = record.oid orelse return error.MissingDeltaBase;
        const offset = std.math.cast(u32, record.offset) orelse return error.PackTooLarge;
        entry.* = .{ .oid = oid, .offset = offset, .crc = record.crc };
        fanout[oid[0]] += 1;
    }
    std.mem.sort(IndexEntry, entries, {}, struct {
        fn less(_: void, a: IndexEntry, b: IndexEntry) bool {
            return std.mem.order(u8, &a.oid, &b.oid) == .lt;
        }
    }.less);
    var index: std.Io.Writer.Allocating = .init(repo.allocator);
    defer index.deinit();
    try index.writer.writeAll("\xfftOc\x00\x00\x00\x02");
    var cumulative: u32 = 0;
    for (fanout) |value| {
        cumulative += value;
        try index.writer.writeInt(u32, cumulative, .big);
    }
    for (entries) |entry| try index.writer.writeAll(&entry.oid);
    for (entries) |entry| try index.writer.writeInt(u32, entry.crc, .big);
    for (entries) |entry| try index.writer.writeInt(u32, entry.offset, .big);
    try index.writer.writeAll(&digest);
    var index_digest: objects.Oid = undefined;
    std.crypto.hash.Sha1.hash(index.written(), &index_digest, .{});
    try index.writer.writeAll(&index_digest);
    const hex = objects.formatOid(digest);
    var name_buffer: [80]u8 = undefined;
    try repo.write(try std.mem.print(&name_buffer, "objects/pack/pack-{s}.pack", .{hex}), bytes);
    try repo.write(try std.mem.print(&name_buffer, "objects/pack/pack-{s}.idx", .{hex}), index.written());
    if (promisor) try repo.write(try std.mem.print(&name_buffer, "objects/pack/pack-{s}.promisor", .{hex}), "");
    repo.invalidatePacks();
}

test "packet reader validates lengths and flush packets" {
    var reader: PacketReader = .{ .bytes = "0008abcd0000", .offset = 0 };
    try std.testing.expectEqualStrings("abcd", (try reader.next()) orelse return error.MissingPacket);
    try std.testing.expectEqualStrings("", (try reader.next()) orelse return error.MissingPacket);
    try std.testing.expect(try reader.next() == null);
    var broken: PacketReader = .{ .bytes = "0007x", .offset = 0 };
    try std.testing.expectError(error.InvalidPacket, broken.next());
}

fn capability(bytes: []const u8, name: []const u8) !bool {
    var reader: PacketReader = .{ .bytes = bytes, .offset = 0 };
    for (0..Repo.max_refs + 4) |_| {
        const line = try reader.next() orelse return false;
        const zero = std.mem.findScalar(u8, line, 0) orelse continue;
        var tokens = std.mem.tokenizeAny(u8, line[zero + 1 ..], " \n");
        while (tokens.next()) |token| if (std.mem.eql(u8, token, name)) return true;
        return false;
    }
    return error.TooManyRefs;
}

fn download(
    client: *std.http.Client,
    repo: Repo,
    base: []const u8,
    wanted: []const objects.Oid,
    advertised: []const u8,
    filter: bool,
    have_head: bool,
) !void {
    if (wanted.len == 0 or wanted.len > Repo.max_refs) return error.InvalidArguments;
    var body: std.Io.Writer.Allocating = .init(repo.allocator);
    defer body.deinit();
    const sideband = try capability(advertised, "side-band-64k");
    const ofs_delta = try capability(advertised, "ofs-delta");
    const filtered = filter and try capability(advertised, "filter");
    for (wanted, 0..) |oid, i| {
        var line_buf: [160]u8 = undefined;
        const first = i == 0;
        const line = try std.mem.print(&line_buf, "want {s}{s}{s}{s}\n", .{
            objects.formatOid(oid),
            if (first and sideband) " side-band-64k" else "",
            if (first and ofs_delta) " ofs-delta" else "",
            if (first and filtered) " filter" else "",
        });
        try packet(&body.writer, line);
    }
    if (filtered) try packet(&body.writer, "filter blob:none\n");
    try body.writer.writeAll("0000");
    if (have_head) {
        const head = repo.resolve("HEAD") catch |err| switch (err) {
            error.UnknownRef, error.FileNotFound => null,
            else => return err,
        };
        if (head) |oid| {
            var line: [64]u8 = undefined;
            try packet(&body.writer, try std.mem.print(&line, "have {s}\n", .{objects.formatOid(oid)}));
        }
    }
    try packet(&body.writer, "done\n");
    const upload_url = try repo.allocator.print("{s}/git-upload-pack", .{base});
    defer repo.allocator.free(upload_url);
    const response = try request(client, repo.allocator, upload_url, body.written(), pack.max_pack_bytes + 1024 * 1024);
    defer repo.allocator.free(response);
    var wire: PacketReader = .{ .bytes = response, .offset = 0 };
    var write_pos: usize = 0;
    for (0..max_packets) |_| {
        if (!sideband and std.mem.startsWith(u8, response[wire.offset..], "PACK")) {
            const remaining = response.len - wire.offset;
            if (remaining > pack.max_pack_bytes - write_pos) return error.PackTooLarge;
            @memmove(response[write_pos..][0..remaining], response[wire.offset..]);
            write_pos += remaining;
            break;
        }
        const line = try wire.next() orelse break;
        if (line.len == 0) continue;
        switch (line[0]) {
            1 => {
                const payload_len = line.len - 1;
                if (payload_len > pack.max_pack_bytes - write_pos) return error.PackTooLarge;
                const src_start = wire.offset - payload_len;
                @memmove(response[write_pos..][0..payload_len], response[src_start..][0..payload_len]);
                write_pos += payload_len;
            },
            2 => {},
            3 => return error.RemoteFailure,
            else => if (!std.mem.startsWith(u8, line, "NAK") and !std.mem.startsWith(u8, line, "ACK")) return error.InvalidPacket,
        }
    }
    try importPack(repo, response[0..write_pos], filtered);
}

/// Retrieves an omitted object from the configured partial-clone remote.
pub fn fetchMissing(repo: Repo, oid: objects.Oid) !void {
    if (!try repo.hasPromisorPacks()) return error.UnknownObject;
    const config = try repo.read("config");
    defer repo.allocator.free(config);
    const remote = config_file.value(config, "extensions", "partialClone") orelse return error.UnknownObject;
    const section = try repo.allocator.print("remote \"{s}\"", .{remote});
    defer repo.allocator.free(section);
    const url = config_file.value(config, section, "url") orelse return error.UnknownRemote;
    const base = std.mem.trimEnd(u8, url, "/");
    var client: std.http.Client = .{ .allocator = repo.allocator, .io = repo.io };
    defer client.deinit();
    const advertise_url = try repo.allocator.print("{s}/info/refs?service=git-upload-pack", .{base});
    defer repo.allocator.free(advertise_url);
    const advertised = try request(&client, repo.allocator, advertise_url, null, max_advertisement_bytes);
    defer repo.allocator.free(advertised);
    try download(&client, repo, base, &.{oid}, advertised, false, false);
}
