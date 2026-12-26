// SPDX-License-Identifier: GPL-3.0-only
//! Git smart HTTP v0 transport with certificate verification through std.http.
const std = @import("std");
const config_file = @import("config.zig");
const graph = @import("graph.zig");
const Repo = @import("Repo.zig");
const objects = @import("objects.zig");
const pack = @import("pack.zig");
const zlib = @import("zlib.zig");

const max_advertisement_bytes: usize = 8 * 1024 * 1024;
const max_status_bytes: usize = 1024 * 1024;
const max_packets: usize = 1000000;
const max_delta_depth: usize = 64;
const max_push_refspecs: usize = 64;
const none_idx: u32 = std.math.maxInt(u32);
pub const Ref = struct { oid: objects.Oid, name: []const u8 };
pub const PushOptions = struct {
    set_upstream: bool = false,
    dry_run: bool = false,
    url_override: ?[]const u8 = null,
};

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
fn requestWithContentType(
    client: *std.http.Client,
    allocator: std.mem.Allocator,
    url: []const u8,
    payload: ?[]u8,
    content_type: []const u8,
    limit: usize,
) ![]u8 {
    var url_buf: [4096]u8 = @splat(0);
    if (url.len == 0 or url.len > url_buf.len) return error.UnsupportedTransport;
    @memcpy(url_buf[0..url.len], url);
    var current_url: []const u8 = url_buf[0..url.len];
    var current_payload = payload;
    var started_https = false;

    for (0..6) |hop| {
        const uri = try std.Uri.parse(current_url);
        const is_https = std.mem.eql(u8, uri.scheme, "https");
        const is_http = std.mem.eql(u8, uri.scheme, "http");
        if (!is_https and !is_http) return error.UnsupportedTransport;
        if (uri.user != null or uri.password != null) return error.UnsupportedCredentials;
        if (hop == 0) {
            started_https = is_https;
        } else if (started_https and !is_https) {
            return error.InsecureRedirect;
        }
        var req = try client.request(if (current_payload == null) .GET else .POST, uri, .{
            .keep_alive = true,
            .redirect_behavior = .unhandled,
            .headers = .{ .content_type = .{ .override = content_type } },
        });
        defer req.deinit();
        if (current_payload) |body| try req.sendBodyComplete(body) else try req.sendBodiless();
        var header_buf: [8192]u8 = undefined;
        var response = try req.receiveHead(&header_buf);
        switch (response.head.status) {
            .ok => {
                var read_buf: [16384]u8 = undefined;
                return response.reader(&read_buf).allocRemaining(allocator, .limited(limit));
            },
            .moved_permanently, .found, .see_other, .temporary_redirect, .permanent_redirect => {
                if (hop == 5) return error.TooManyRedirects;
                const location = response.head.location orelse return error.HttpStatus;
                if (response.head.status == .see_other or response.head.status == .moved_permanently or response.head.status == .found) {
                    current_payload = null;
                }
                if (std.mem.startsWith(u8, location, "https://") or std.mem.startsWith(u8, location, "http://")) {
                    if (location.len > url_buf.len) return error.UnsupportedTransport;
                    @memcpy(url_buf[0..location.len], location);
                    current_url = url_buf[0..location.len];
                } else if (std.mem.startsWith(u8, location, "/") and !std.mem.startsWith(u8, location, "//")) {
                    const host = switch (uri.host orelse return error.UnsupportedTransport) {
                        .raw => |h| h,
                        .percent_encoded => |h| h,
                    };
                    const is_ipv6 = std.mem.findScalar(u8, host, ':') != null;
                    var next_buf: [4096]u8 = undefined;
                    const next_url = if (uri.port) |p|
                        (if (is_ipv6)
                            std.mem.print(&next_buf, "{s}://[{s}]:{d}{s}", .{ uri.scheme, host, p, location })
                        else
                            std.mem.print(&next_buf, "{s}://{s}:{d}{s}", .{ uri.scheme, host, p, location })) catch return error.UnsupportedTransport
                    else
                        (if (is_ipv6)
                            std.mem.print(&next_buf, "{s}://[{s}]{s}", .{ uri.scheme, host, location })
                        else
                            std.mem.print(&next_buf, "{s}://{s}{s}", .{ uri.scheme, host, location })) catch return error.UnsupportedTransport;
                    @memcpy(url_buf[0..next_url.len], next_url);
                    current_url = url_buf[0..next_url.len];
                } else {
                    return error.UnsupportedTransport;
                }
            },
            else => return error.HttpStatus,
        }
    }
    return error.TooManyRedirects;
}

/// Caller frees the returned body.
fn request(client: *std.http.Client, allocator: std.mem.Allocator, url: []const u8, payload: ?[]u8, limit: usize) ![]u8 {
    return requestWithContentType(client, allocator, url, payload, "application/x-git-upload-pack-request", limit);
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
        if (std.mem.eql(u8, name, "capabilities^{}")) continue;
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

pub const FetchOptions = struct {
    prune: bool = false,
    dry_run: bool = false,
    porcelain: bool = false,
    force: bool = false,
    no_tags: bool = false,
    refspecs: []const []const u8 = &.{},
    output: ?*std.Io.Writer = null,
    head_symref_out: ?*?[]u8 = null,
};

const PlannedRef = struct {
    dst: []u8,
    oid: objects.Oid,
    forced: bool,
    is_tag: bool,
};

fn normalizeSrcRef(buf: *[4096]u8, src: []const u8) ![]const u8 {
    if (std.mem.startsWith(u8, src, "refs/") or std.mem.eql(u8, src, "HEAD")) return src;
    return std.mem.print(buf, "refs/heads/{s}", .{src}) catch return error.InvalidRef;
}

fn normalizeDstRef(buf: *[4096]u8, dst: []const u8) ![]const u8 {
    if (std.mem.startsWith(u8, dst, "refs/")) return dst;
    return std.mem.print(buf, "refs/heads/{s}", .{dst}) catch return error.InvalidRef;
}

/// Fetches a complete pack, stores verified objects, and then updates remote refs (or prints porcelain plan on --dry-run).
pub fn fetch(repo: Repo, url: []const u8, remote: []const u8, prune: bool) !void {
    return fetchWithOptions(repo, url, remote, .{ .prune = prune });
}

pub fn fetchWithOptions(repo: Repo, url: []const u8, remote: []const u8, opts: FetchOptions) !void {
    if (!Repo.validPath(remote) or std.mem.findScalar(u8, remote, '/') != null) return error.InvalidRemote;
    const base = std.mem.trimEnd(u8, url, "/");
    var client: std.http.Client = .{ .allocator = repo.allocator, .io = repo.io };
    defer client.deinit();
    const advertise_url = try repo.allocator.print("{s}/info/refs?service=git-upload-pack", .{base});
    defer repo.allocator.free(advertise_url);
    const bytes = try request(&client, repo.allocator, advertise_url, null, max_advertisement_bytes);
    defer repo.allocator.free(bytes);
    if (opts.head_symref_out) |out_sym| {
        if (findHeadSymref(bytes)) |sym| {
            out_sym.* = try repo.allocator.dupe(u8, sym);
        } else {
            out_sym.* = null;
        }
    }
    const refs = try advertisement(repo.allocator, bytes);
    defer repo.allocator.free(refs);

    var planned: std.ArrayList(PlannedRef) = .empty;
    defer {
        for (planned.items) |p| repo.allocator.free(p.dst);
        planned.deinit(repo.allocator);
    }

    if (opts.refspecs.len > 0) {
        for (opts.refspecs) |raw_spec| {
            var spec = raw_spec;
            var spec_force = opts.force;
            if (spec.len > 0 and spec[0] == '+') {
                spec_force = true;
                spec = spec[1..];
            }
            const colon = std.mem.findScalar(u8, spec, ':');
            const src_raw = if (colon) |c| spec[0..c] else spec;
            const dst_raw = if (colon) |c| spec[c + 1 ..] else "";
            if (src_raw.len == 0) continue;

            if (std.mem.endsWith(u8, src_raw, "/*") and std.mem.endsWith(u8, dst_raw, "/*")) {
                const src_prefix = src_raw[0 .. src_raw.len - 1];
                const dst_prefix = dst_raw[0 .. dst_raw.len - 1];
                for (refs) |ref| {
                    if (!std.mem.startsWith(u8, ref.name, src_prefix)) continue;
                    if (planned.items.len >= Repo.max_refs) return error.TooManyRefs;
                    const suffix = ref.name[src_prefix.len..];
                    const dst = try repo.allocator.print("{s}{s}", .{ dst_prefix, suffix });
                    errdefer repo.allocator.free(dst);
                    if (!std.mem.startsWith(u8, dst, "refs/") or !Repo.validRef(dst)) return error.InvalidRef;
                    try planned.append(repo.allocator, .{
                        .dst = dst,
                        .oid = ref.oid,
                        .forced = spec_force,
                        .is_tag = std.mem.startsWith(u8, dst, "refs/tags/"),
                    });
                }
            } else {
                var src_buf: [4096]u8 = undefined;
                const src_norm = try normalizeSrcRef(&src_buf, src_raw);
                for (refs) |ref| {
                    if (!std.mem.eql(u8, ref.name, src_raw) and !std.mem.eql(u8, ref.name, src_norm)) continue;
                    if (planned.items.len >= Repo.max_refs) return error.TooManyRefs;
                    const dst = if (dst_raw.len > 0) blk: {
                        var dst_buf: [4096]u8 = undefined;
                        const norm = try normalizeDstRef(&dst_buf, dst_raw);
                        if (!std.mem.startsWith(u8, norm, "refs/") or !Repo.validRef(norm)) return error.InvalidRef;
                        break :blk try repo.allocator.dupe(u8, norm);
                    } else try repo.allocator.dupe(u8, "FETCH_HEAD");
                    errdefer repo.allocator.free(dst);
                    try planned.append(repo.allocator, .{
                        .dst = dst,
                        .oid = ref.oid,
                        .forced = spec_force,
                        .is_tag = std.mem.startsWith(u8, dst, "refs/tags/"),
                    });
                    break;
                }
            }
        }
    } else {
        for (refs) |ref| {
            if (std.mem.startsWith(u8, ref.name, "refs/heads/")) {
                if (planned.items.len >= Repo.max_refs) return error.TooManyRefs;
                const dst = try repo.allocator.print("refs/remotes/{s}/{s}", .{ remote, ref.name[11..] });
                errdefer repo.allocator.free(dst);
                if (!Repo.validRef(dst)) return error.InvalidRef;
                try planned.append(repo.allocator, .{
                    .dst = dst,
                    .oid = ref.oid,
                    .forced = true,
                    .is_tag = false,
                });
            } else if (!opts.no_tags and std.mem.startsWith(u8, ref.name, "refs/tags/")) {
                if (planned.items.len >= Repo.max_refs) return error.TooManyRefs;
                const dst = try repo.allocator.dupe(u8, ref.name);
                errdefer repo.allocator.free(dst);
                if (!Repo.validRef(dst)) return error.InvalidRef;
                try planned.append(repo.allocator, .{
                    .dst = dst,
                    .oid = ref.oid,
                    .forced = opts.force,
                    .is_tag = true,
                });
            }
        }
    }

    // Quarantined fetches (GIT_OBJECT_DIRECTORY set) download into the quarantine directory
    // even under --dry-run so callers can inspect fetched commits before updating refs.
    const should_download = !opts.dry_run or repo.objects_dir != null;
    if (should_download) {
        var wanted: std.ArrayList(objects.Oid) = .empty;
        defer wanted.deinit(repo.allocator);
        for (planned.items) |item| {
            if (try repo.hasObject(item.oid)) continue;
            try wanted.append(repo.allocator, item.oid);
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
    }

    var fetch_head_buf: std.Io.Writer.Allocating = .init(repo.allocator);
    defer fetch_head_buf.deinit();

    const zero_oid: objects.Oid = @splat(0);
    for (planned.items) |item| {
        if (should_download and !try repo.hasObject(item.oid)) return error.UnknownObject;
        if (std.mem.eql(u8, item.dst, "FETCH_HEAD")) {
            if (!opts.dry_run) {
                try fetch_head_buf.writer.print("{s}\t\t{s}\n", .{ objects.formatOid(item.oid), base });
            }
            continue;
        }
        const old_oid: ?objects.Oid = repo.resolve(item.dst) catch |err| switch (err) {
            error.UnknownRef => null,
            else => return err,
        };
        if (old_oid) |old| {
            if (std.mem.eql(u8, &old, &item.oid)) continue;
        }
        var is_ff = true;
        if (old_oid) |old| {
            if (should_download) {
                is_ff = graph.contains(repo, old, item.oid) catch false;
                if (!is_ff and !item.forced) return error.NonFastForward;
            }
        }
        const flag: u8 = if (old_oid == null)
            '*'
        else if (item.is_tag)
            't'
        else if (!is_ff)
            '+'
        else
            ' ';
        if (opts.porcelain) {
            if (opts.output) |out| {
                try out.print("{c} {s} {s} {s}\n", .{
                    flag,
                    objects.formatOid(old_oid orelse zero_oid),
                    objects.formatOid(item.oid),
                    item.dst,
                });
            }
        }
        if (!opts.dry_run) {
            var line_buf: [41]u8 = undefined;
            try repo.write(item.dst, try std.mem.print(&line_buf, "{s}\n", .{objects.formatOid(item.oid)}));
        }
    }
    if (!opts.dry_run and fetch_head_buf.written().len > 0) {
        try repo.write("FETCH_HEAD", fetch_head_buf.written());
    }

    if (opts.prune and opts.refspecs.len == 0) {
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
            if (!remote_heads.contains(local.name[prefix.len..])) {
                if (opts.porcelain) {
                    if (opts.output) |out| {
                        try out.print("- {s} {s} {s}\n", .{
                            objects.formatOid(local.oid),
                            objects.formatOid(zero_oid),
                            local.name,
                        });
                    }
                }
                if (!opts.dry_run) try repo.deleteRef(local.name);
            }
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
    // Tells the server which parents this repository lacks, so that it does not expect them here.
    for (repo.shallow) |oid| {
        var line_buf: [64]u8 = undefined;
        try packet(&body.writer, try std.mem.print(&line_buf, "shallow {s}\n", .{objects.formatOid(oid)}));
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

fn isHttpUrl(text: []const u8) bool {
    return std.mem.startsWith(u8, text, "http://") or std.mem.startsWith(u8, text, "https://");
}

fn validRemoteName(name: []const u8) bool {
    return Repo.validPath(name) and std.mem.findScalar(u8, name, '/') == null and std.mem.findAny(u8, name, "\"\r\n") == null;
}

/// Caller frees the returned URL slice.
fn resolveTargetUrl(repo: Repo, target: []const u8) ![]u8 {
    if (isHttpUrl(target)) return repo.allocator.dupe(u8, target);
    if (!validRemoteName(target)) return error.InvalidRemote;
    const cfg = try repo.read("config");
    defer repo.allocator.free(cfg);
    const section = try repo.allocator.print("remote \"{s}\"", .{target});
    defer repo.allocator.free(section);
    const url = config_file.value(cfg, section, "url") orelse return error.UnknownRemote;
    return repo.allocator.dupe(u8, url);
}

fn matchesLsRemoteFilter(ref_name: []const u8, heads_only: bool, tags_only: bool, patterns: []const []const u8) bool {
    if (heads_only or tags_only) {
        const is_head = heads_only and std.mem.startsWith(u8, ref_name, "refs/heads/");
        const is_tag = tags_only and std.mem.startsWith(u8, ref_name, "refs/tags/");
        if (!is_head and !is_tag) return false;
    }
    if (patterns.len == 0) return true;
    for (patterns) |pat| {
        if (pat.len == 0) continue;
        if (std.mem.eql(u8, ref_name, pat)) return true;
        if (ref_name.len > pat.len and ref_name[ref_name.len - pat.len - 1] == '/' and std.mem.endsWith(u8, ref_name, pat)) {
            return true;
        }
    }
    return false;
}

/// Lists references from a remote name or HTTP(S) URL, filtered by heads, tags, and patterns.
pub fn lsRemote(
    repo: Repo,
    target: []const u8,
    heads_only: bool,
    tags_only: bool,
    patterns: []const []const u8,
    writer: *std.Io.Writer,
) !void {
    return lsRemoteWithSymref(repo, target, heads_only, tags_only, false, patterns, writer);
}

fn findHeadSymref(bytes: []const u8) ?[]const u8 {
    var reader: PacketReader = .{ .bytes = bytes, .offset = 0 };
    for (0..max_packets) |_| {
        const line = (reader.next() catch return null) orelse return null;
        if (line.len == 0 or std.mem.startsWith(u8, line, "# service=")) continue;
        const nul = std.mem.findScalar(u8, line, 0) orelse return null;
        const caps_raw = std.mem.trimEnd(u8, line[nul + 1 ..], "\r\n");
        var caps = std.mem.tokenizeScalar(u8, caps_raw, ' ');
        while (caps.next()) |cap| {
            if (std.mem.startsWith(u8, cap, "symref=HEAD:")) {
                const sym = cap["symref=HEAD:".len..];
                if (sym.len > 0 and Repo.validRef(sym)) return sym;
            }
        }
        return null;
    }
    return null;
}

pub fn lsRemoteUrlWithSymref(
    allocator: std.mem.Allocator,
    io: std.Io,
    url: []const u8,
    heads_only: bool,
    tags_only: bool,
    show_symref: bool,
    patterns: []const []const u8,
    writer: *std.Io.Writer,
) !void {
    const base = std.mem.trimEnd(u8, url, "/");
    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();
    const advertise_url = try allocator.print("{s}/info/refs?service=git-upload-pack", .{base});
    defer allocator.free(advertise_url);
    const bytes = try request(&client, allocator, advertise_url, null, max_advertisement_bytes);
    defer allocator.free(bytes);
    const refs = try advertisement(allocator, bytes);
    defer allocator.free(refs);
    if (show_symref) {
        if (findHeadSymref(bytes)) |sym| {
            if (matchesLsRemoteFilter("HEAD", heads_only, tags_only, patterns)) {
                try writer.print("ref: {s}\tHEAD\n", .{sym});
            }
        }
    }
    for (refs) |ref| {
        if (!matchesLsRemoteFilter(ref.name, heads_only, tags_only, patterns)) continue;
        try writer.print("{s}\t{s}\n", .{ objects.formatOid(ref.oid), ref.name });
    }
}

pub fn lsRemoteWithSymref(
    repo: Repo,
    target: []const u8,
    heads_only: bool,
    tags_only: bool,
    show_symref: bool,
    patterns: []const []const u8,
    writer: *std.Io.Writer,
) !void {
    const url = try resolveTargetUrl(repo, target);
    defer repo.allocator.free(url);
    try lsRemoteUrlWithSymref(repo.allocator, repo.io, url, heads_only, tags_only, show_symref, patterns, writer);
}

fn writeZlibStored(writer: *std.Io.Writer, data: []const u8) !void {
    try writer.writeAll(&.{ 0x78, 0x01 });
    var adler: u32 = 1;
    if (data.len == 0) {
        try writer.writeByte(1);
        try writer.writeInt(u16, 0, .little);
        try writer.writeInt(u16, 0xffff, .little);
    } else {
        var offset: usize = 0;
        while (offset < data.len) {
            const chunk_len = @min(data.len - offset, 65535);
            const block_u16 = std.math.cast(u16, chunk_len) orelse return error.Overflow;
            const is_final = chunk_len == data.len - offset;
            try writer.writeByte(if (is_final) 1 else 0);
            try writer.writeInt(u16, block_u16, .little);
            try writer.writeInt(u16, ~block_u16, .little);
            const slice = data[offset..][0..chunk_len];
            try writer.writeAll(slice);
            adler = zlib.adler32Update(adler, slice);
            offset += chunk_len;
        }
    }
    try writer.writeInt(u32, adler, .big);
}

/// Builds a canonical Git packfile v2 containing `oids` with SHA-1 trailer.
/// Caller frees the returned bytes with `allocator`.
pub fn buildPack(repo: Repo, oids: []const objects.Oid, allocator: std.mem.Allocator) ![]u8 {
    if (oids.len > pack.max_pack_objects) return error.TooManyObjects;
    const count = std.math.cast(u32, oids.len) orelse return error.TooManyObjects;
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try out.writer.writeAll("PACK");
    try out.writer.writeInt(u32, 2, .big);
    try out.writer.writeInt(u32, count, .big);
    for (oids) |oid| {
        const obj = try repo.object(oid);
        defer repo.allocator.free(obj.data);
        if (obj.data.len > objects.max_object_bytes) return error.ObjectTooLarge;
        const kind_code: u8 = switch (obj.kind) {
            .commit => 1,
            .tree => 2,
            .blob => 3,
            .tag => 4,
        };
        var size_rem: u64 = obj.data.len;
        var first: u8 = (kind_code << 4) | @as(u8, @truncate(size_rem & 0x0f));
        size_rem >>= 4;
        if (size_rem != 0) first |= 0x80;
        try out.writer.writeByte(first);
        while (size_rem != 0) {
            var next_byte: u8 = @truncate(size_rem & 0x7f);
            size_rem >>= 7;
            if (size_rem != 0) next_byte |= 0x80;
            try out.writer.writeByte(next_byte);
        }
        try writeZlibStored(&out.writer, obj.data);
        if (out.written().len > pack.max_pack_bytes - 20) return error.PackTooLarge;
    }
    var digest: objects.Oid = undefined;
    std.crypto.hash.Sha1.hash(out.written(), &digest, .{});
    try out.writer.writeAll(&digest);
    return out.toOwnedSlice();
}

const PushSpec = struct {
    dst: []u8,
    local_branch: ?[]u8,
    new_oid: objects.Oid,
    old_oid: objects.Oid,
    up_to_date: bool,
};

fn freePushSpecs(allocator: std.mem.Allocator, specs: []const PushSpec) void {
    for (specs) |spec| {
        allocator.free(spec.dst);
        if (spec.local_branch) |branch| allocator.free(branch);
    }
}

fn refExists(repo: Repo, full_ref: []const u8) !bool {
    if (!Repo.validRef(full_ref)) return false;
    _ = repo.resolve(full_ref) catch |err| switch (err) {
        error.UnknownRef, error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

fn collectTreeObjects(
    repo: Repo,
    root_tree: objects.Oid,
    skip_set: ?*const std.AutoHashMapUnmanaged(objects.Oid, void),
    out_set: *std.AutoHashMapUnmanaged(objects.Oid, void),
    out_list: ?*std.ArrayList(objects.Oid),
) !void {
    if (skip_set) |skip| {
        if (skip.contains(root_tree)) return;
    }
    if (out_set.contains(root_tree)) return;

    var queue: std.ArrayList(objects.Oid) = .empty;
    defer queue.deinit(repo.allocator);
    try queue.append(repo.allocator, root_tree);

    var cursor: usize = 0;
    while (cursor < queue.items.len) : (cursor += 1) {
        const tree_oid = queue.items[cursor];
        if (skip_set) |skip| {
            if (skip.contains(tree_oid)) continue;
        }
        if (out_set.contains(tree_oid)) continue;
        if (out_set.count() >= pack.max_pack_objects) return error.TooManyObjects;
        try out_set.ensureUnusedCapacity(repo.allocator, 1);
        if (out_list) |list| {
            if (list.items.len >= pack.max_pack_objects) return error.TooManyObjects;
            try list.ensureUnusedCapacity(repo.allocator, 1);
            list.appendAssumeCapacity(tree_oid);
        }
        out_set.putAssumeCapacity(tree_oid, {});

        const obj = try repo.object(tree_oid);
        defer repo.allocator.free(obj.data);
        if (obj.kind != .tree) return error.InvalidTree;

        var pos: usize = 0;
        while (pos < obj.data.len) {
            const rest = obj.data[pos..];
            const space = std.mem.findScalar(u8, rest, ' ') orelse return error.InvalidTree;
            const zero = std.mem.findScalar(u8, rest, 0) orelse return error.InvalidTree;
            if (zero <= space or rest.len - zero - 1 < 20) return error.InvalidTree;
            const mode = try std.fmt.parseInt(u32, rest[0..space], 8);
            const entry_oid: objects.Oid = rest[zero + 1 ..][0..20].*;
            pos += zero + 21;

            if (mode == 0o160000) continue;
            if (skip_set) |skip| {
                if (skip.contains(entry_oid)) continue;
            }
            if (out_set.contains(entry_oid)) continue;
            if (mode == 0o40000) {
                if (queue.items.len >= pack.max_pack_objects) return error.TooManyObjects;
                try queue.append(repo.allocator, entry_oid);
            } else {
                if (out_set.count() >= pack.max_pack_objects) return error.TooManyObjects;
                try out_set.ensureUnusedCapacity(repo.allocator, 1);
                if (out_list) |list| {
                    if (list.items.len >= pack.max_pack_objects) return error.TooManyObjects;
                    try list.ensureUnusedCapacity(repo.allocator, 1);
                    list.appendAssumeCapacity(entry_oid);
                }
                out_set.putAssumeCapacity(entry_oid, {});
            }
        }
    }
}

/// Collects commits, tags, trees, and blobs needed for pushing `specs` while skipping objects
/// already present on the remote. Caller frees the returned slice with `repo.allocator`.
fn collectPushObjects(
    repo: Repo,
    specs: []const PushSpec,
    remote_refs: []const Ref,
) ![]objects.Oid {
    var remote_have: std.AutoHashMapUnmanaged(objects.Oid, void) = .empty;
    defer remote_have.deinit(repo.allocator);
    const remote_cap = std.math.cast(u32, remote_refs.len) orelse return error.TooManyRefs;
    try remote_have.ensureTotalCapacity(repo.allocator, remote_cap);
    for (remote_refs) |ref| {
        remote_have.putAssumeCapacity(ref.oid, {});
    }

    var to_send: std.ArrayList(objects.Oid) = .empty;
    errdefer to_send.deinit(repo.allocator);
    var sent_set: std.AutoHashMapUnmanaged(objects.Oid, void) = .empty;
    defer sent_set.deinit(repo.allocator);

    var commit_queue: std.ArrayList(objects.Oid) = .empty;
    defer commit_queue.deinit(repo.allocator);
    var visited_commits: std.AutoHashMapUnmanaged(objects.Oid, void) = .empty;
    defer visited_commits.deinit(repo.allocator);
    var boundary_commits: std.ArrayList(objects.Oid) = .empty;
    defer boundary_commits.deinit(repo.allocator);
    var boundary_seen: std.AutoHashMapUnmanaged(objects.Oid, void) = .empty;
    defer boundary_seen.deinit(repo.allocator);
    var trees_to_collect: std.ArrayList(objects.Oid) = .empty;
    defer trees_to_collect.deinit(repo.allocator);

    for (specs) |spec| {
        if (spec.up_to_date) continue;
        var cur = spec.new_oid;
        for (0..16) |_| {
            if (remote_have.contains(cur)) {
                if (!boundary_seen.contains(cur)) {
                    try boundary_seen.ensureUnusedCapacity(repo.allocator, 1);
                    try boundary_commits.ensureUnusedCapacity(repo.allocator, 1);
                    boundary_seen.putAssumeCapacity(cur, {});
                    boundary_commits.appendAssumeCapacity(cur);
                }
                break;
            }
            const obj = try repo.object(cur);
            defer repo.allocator.free(obj.data);
            switch (obj.kind) {
                .commit => {
                    if (!visited_commits.contains(cur)) {
                        if (commit_queue.items.len >= graph.max_commits or commit_queue.items.len >= pack.max_pack_objects) {
                            return error.TooManyObjects;
                        }
                        try visited_commits.ensureUnusedCapacity(repo.allocator, 1);
                        try commit_queue.ensureUnusedCapacity(repo.allocator, 1);
                        visited_commits.putAssumeCapacity(cur, {});
                        commit_queue.appendAssumeCapacity(cur);
                    }
                    break;
                },
                .tag => {
                    if (!sent_set.contains(cur)) {
                        if (to_send.items.len >= pack.max_pack_objects) return error.TooManyObjects;
                        try sent_set.ensureUnusedCapacity(repo.allocator, 1);
                        try to_send.ensureUnusedCapacity(repo.allocator, 1);
                        sent_set.putAssumeCapacity(cur, {});
                        to_send.appendAssumeCapacity(cur);
                    }
                    if (!std.mem.startsWith(u8, obj.data, "object ") or obj.data.len < 48 or obj.data[47] != '\n') {
                        return error.InvalidTag;
                    }
                    cur = try objects.parseOid(obj.data[7..47]);
                },
                .tree => {
                    try trees_to_collect.append(repo.allocator, cur);
                    break;
                },
                .blob => {
                    if (!sent_set.contains(cur)) {
                        if (to_send.items.len >= pack.max_pack_objects) return error.TooManyObjects;
                        try sent_set.ensureUnusedCapacity(repo.allocator, 1);
                        try to_send.ensureUnusedCapacity(repo.allocator, 1);
                        sent_set.putAssumeCapacity(cur, {});
                        to_send.appendAssumeCapacity(cur);
                    }
                    break;
                },
            }
        } else return error.TagChainTooDeep;
    }

    var header: graph.CommitHeader = undefined;
    var commit_cursor: usize = 0;
    while (commit_cursor < commit_queue.items.len) : (commit_cursor += 1) {
        const oid = commit_queue.items[commit_cursor];
        const obj = try repo.object(oid);
        defer repo.allocator.free(obj.data);
        if (obj.kind != .commit) return error.NotCommit;
        try graph.parseHeaderOf(repo, oid, obj.data, &header);

        if (!sent_set.contains(oid)) {
            if (to_send.items.len >= pack.max_pack_objects) return error.TooManyObjects;
            try sent_set.ensureUnusedCapacity(repo.allocator, 1);
            try to_send.ensureUnusedCapacity(repo.allocator, 1);
            sent_set.putAssumeCapacity(oid, {});
            to_send.appendAssumeCapacity(oid);
        }
        try trees_to_collect.append(repo.allocator, header.tree);

        for (header.parents[0..header.parent_count]) |parent| {
            if (remote_have.contains(parent)) {
                if (!boundary_seen.contains(parent)) {
                    try boundary_seen.ensureUnusedCapacity(repo.allocator, 1);
                    try boundary_commits.ensureUnusedCapacity(repo.allocator, 1);
                    boundary_seen.putAssumeCapacity(parent, {});
                    boundary_commits.appendAssumeCapacity(parent);
                }
                continue;
            }
            if (visited_commits.contains(parent)) continue;
            if (commit_queue.items.len >= graph.max_commits or commit_queue.items.len >= pack.max_pack_objects) {
                return error.TooManyObjects;
            }
            try visited_commits.ensureUnusedCapacity(repo.allocator, 1);
            try commit_queue.ensureUnusedCapacity(repo.allocator, 1);
            visited_commits.putAssumeCapacity(parent, {});
            commit_queue.appendAssumeCapacity(parent);
        }
    }

    // Populate remote_objects from boundary commits we have locally so unchanged trees/blobs are skipped.
    var remote_objects: std.AutoHashMapUnmanaged(objects.Oid, void) = .empty;
    defer remote_objects.deinit(repo.allocator);
    for (remote_refs) |ref| {
        if (remote_objects.count() >= pack.max_pack_objects) break;
        try remote_objects.put(repo.allocator, ref.oid, {});
    }
    for (boundary_commits.items) |boundary_oid| {
        if (!try repo.hasObject(boundary_oid)) continue;
        const obj = try repo.object(boundary_oid);
        defer repo.allocator.free(obj.data);
        if (obj.kind != .commit) continue;
        try graph.parseCommitHeader(obj.data, &header);
        try collectTreeObjects(repo, header.tree, null, &remote_objects, null);
    }

    for (trees_to_collect.items) |tree_oid| {
        try collectTreeObjects(repo, tree_oid, &remote_objects, &sent_set, &to_send);
    }

    return to_send.toOwnedSlice(repo.allocator);
}

fn parseReceivePackStatus(response: []const u8, expected_refs: []const []const u8) !void {
    if (expected_refs.len > max_push_refspecs) return error.TooManyRefspecs;
    var ok_seen: [max_push_refspecs]bool = @splat(false);
    var unpack_ok = false;
    var reader: PacketReader = .{ .bytes = response, .offset = 0 };
    for (0..max_packets) |_| {
        const raw = try reader.next() orelse break;
        if (raw.len == 0) continue;
        const line = std.mem.trimEnd(u8, raw, "\r\n");
        if (std.mem.startsWith(u8, line, "unpack ")) {
            if (!std.mem.eql(u8, line, "unpack ok")) return error.PushRejected;
            unpack_ok = true;
        } else if (std.mem.startsWith(u8, line, "ok ")) {
            const ref_name = line[3..];
            for (expected_refs, 0..) |expected, idx| {
                if (std.mem.eql(u8, ref_name, expected)) ok_seen[idx] = true;
            }
        } else if (std.mem.startsWith(u8, line, "ng ")) {
            return error.PushRejected;
        }
    }
    if (!unpack_ok) return error.PushRejected;
    for (0..expected_refs.len) |idx| {
        if (!ok_seen[idx]) return error.PushRejected;
    }
}

pub fn setBranchUpstream(repo: Repo, branch: []const u8, remote: []const u8, merge_ref: []const u8) !void {
    if (branch.len == 0 or std.mem.findAny(u8, branch, "\"\r\n]") != null) return error.InvalidRef;
    if (!validRemoteName(remote)) return error.InvalidRemote;
    if (!Repo.validRef(merge_ref) or std.mem.findAny(u8, merge_ref, "\r\n") != null) return error.InvalidRef;

    const existing = repo.read("config") catch |err| switch (err) {
        error.FileNotFound => try repo.allocator.dupe(u8, ""),
        else => return err,
    };
    defer repo.allocator.free(existing);

    const target_section = try repo.allocator.print("branch \"{s}\"", .{branch});
    defer repo.allocator.free(target_section);

    var out: std.Io.Writer.Allocating = .init(repo.allocator);
    defer out.deinit();

    var in_target = false;
    var found_section = false;
    var wrote_remote = false;
    var wrote_merge = false;

    var lines = std.mem.splitScalar(u8, existing, '\n');
    var first_line = true;
    while (lines.next()) |raw_line| {
        const trimmed = std.mem.trim(u8, raw_line, " \t\r");
        const is_section = trimmed.len >= 2 and trimmed[0] == '[' and trimmed[trimmed.len - 1] == ']';
        if (is_section) {
            if (in_target) {
                if (!wrote_remote) try out.writer.print("\tremote = {s}\n", .{remote});
                if (!wrote_merge) try out.writer.print("\tmerge = {s}\n", .{merge_ref});
                wrote_remote = true;
                wrote_merge = true;
            }
            in_target = std.mem.eql(u8, trimmed[1 .. trimmed.len - 1], target_section);
            if (in_target) found_section = true;
        } else if (in_target and trimmed.len > 0 and trimmed[0] != '#' and trimmed[0] != ';') {
            if (std.mem.cutScalar(u8, trimmed, '=')) |kv| {
                const key = std.mem.trim(u8, kv[0], " \t");
                if (std.ascii.eqlIgnoreCase(key, "remote")) {
                    if (!wrote_remote) {
                        try out.writer.print("\tremote = {s}\n", .{remote});
                        wrote_remote = true;
                    }
                    first_line = false;
                    continue;
                }
                if (std.ascii.eqlIgnoreCase(key, "merge")) {
                    if (!wrote_merge) {
                        try out.writer.print("\tmerge = {s}\n", .{merge_ref});
                        wrote_merge = true;
                    }
                    first_line = false;
                    continue;
                }
            }
        }
        if (raw_line.len == 0 and lines.peek() == null) break;
        if (!first_line or raw_line.len > 0 or existing.len > 0) {
            try out.writer.print("{s}\n", .{raw_line});
        }
        first_line = false;
    }

    if (in_target) {
        if (!wrote_remote) try out.writer.print("\tremote = {s}\n", .{remote});
        if (!wrote_merge) try out.writer.print("\tmerge = {s}\n", .{merge_ref});
    } else if (!found_section) {
        try out.writer.print("[{s}]\n\tremote = {s}\n\tmerge = {s}\n", .{ target_section, remote, merge_ref });
    }

    try repo.write("config", out.written());
}

/// Pushes local references to an HTTP(S) remote using smart-HTTP git-receive-pack.
pub fn push(
    repo: Repo,
    remote_arg: ?[]const u8,
    refspecs: []const []const u8,
    opts: PushOptions,
) !void {
    const head_ref = try repo.head();
    defer if (head_ref) |h| repo.allocator.free(h);
    const current_branch: ?[]const u8 = if (head_ref) |h|
        (if (std.mem.startsWith(u8, h, "refs/heads/")) h["refs/heads/".len..] else null)
    else
        null;

    const cfg = try repo.read("config");
    defer repo.allocator.free(cfg);

    const named_remote: ?[]const u8 = if (remote_arg) |arg|
        (if (isHttpUrl(arg)) null else arg)
    else if (current_branch) |br| blk: {
        const branch_section = try repo.allocator.print("branch \"{s}\"", .{br});
        defer repo.allocator.free(branch_section);
        break :blk config_file.value(cfg, branch_section, "remote") orelse "origin";
    } else "origin";

    const url: []const u8 = if (opts.url_override) |ov|
        ov
    else if (named_remote) |remote_name| blk: {
        if (!validRemoteName(remote_name)) return error.InvalidRemote;
        const section = try repo.allocator.print("remote \"{s}\"", .{remote_name});
        defer repo.allocator.free(section);
        break :blk config_file.value(cfg, section, "pushurl") orelse config_file.value(cfg, section, "url") orelse return error.UnknownRemote;
    } else remote_arg orelse return error.UnknownRemote;

    var specs: std.ArrayList(PushSpec) = .empty;
    defer {
        freePushSpecs(repo.allocator, specs.items);
        specs.deinit(repo.allocator);
    }

    const zero_oid: objects.Oid = @splat(0);
    if (refspecs.len == 0) {
        const br = current_branch orelse return error.DetachedHead;
        const full_ref = try repo.allocator.print("refs/heads/{s}", .{br});
        errdefer repo.allocator.free(full_ref);
        if (!Repo.validRef(full_ref)) return error.InvalidRef;
        const new_oid = try graph.resolveRev(repo, full_ref);
        const br_copy = try repo.allocator.dupe(u8, br);
        errdefer repo.allocator.free(br_copy);
        try specs.append(repo.allocator, .{
            .dst = full_ref,
            .local_branch = br_copy,
            .new_oid = new_oid,
            .old_oid = zero_oid,
            .up_to_date = false,
        });
    } else {
        if (refspecs.len > max_push_refspecs) return error.TooManyRefspecs;
        for (refspecs) |raw_spec| {
            if (raw_spec.len == 0) return error.InvalidRefspec;
            const raw_src: []const u8, const raw_dst_opt: ?[]const u8 = if (std.mem.cutScalar(u8, raw_spec, ':')) |parts|
                .{ parts[0], parts[1] }
            else
                .{ raw_spec, null };
            if (raw_src.len == 0) return error.InvalidRefspec;
            if (raw_dst_opt) |d| {
                if (d.len == 0) return error.InvalidRefspec;
            }
            const new_oid = try graph.resolveRev(repo, raw_src);

            const resolved: struct { dst: []u8, local_branch: ?[]u8 } = if (raw_dst_opt) |raw_dst| blk: {
                const dst = if (std.mem.startsWith(u8, raw_dst, "refs/"))
                    try repo.allocator.dupe(u8, raw_dst)
                else
                    try repo.allocator.print("refs/heads/{s}", .{raw_dst});
                errdefer repo.allocator.free(dst);
                const local_br: ?[]u8 = if (std.mem.startsWith(u8, raw_src, "refs/heads/"))
                    try repo.allocator.dupe(u8, raw_src["refs/heads/".len..])
                else if (std.mem.eql(u8, raw_src, "HEAD"))
                    if (current_branch) |br| try repo.allocator.dupe(u8, br) else null
                else br_blk: {
                    const candidate = try repo.allocator.print("refs/heads/{s}", .{raw_src});
                    defer repo.allocator.free(candidate);
                    break :br_blk if (try refExists(repo, candidate)) try repo.allocator.dupe(u8, raw_src) else null;
                };
                break :blk .{ .dst = dst, .local_branch = local_br };
            } else blk: {
                if (std.mem.eql(u8, raw_src, "HEAD")) {
                    const br = current_branch orelse return error.DetachedHead;
                    const dst = try repo.allocator.print("refs/heads/{s}", .{br});
                    errdefer repo.allocator.free(dst);
                    const local_br = try repo.allocator.dupe(u8, br);
                    break :blk .{ .dst = dst, .local_branch = local_br };
                } else if (std.mem.startsWith(u8, raw_src, "refs/")) {
                    const dst = try repo.allocator.dupe(u8, raw_src);
                    errdefer repo.allocator.free(dst);
                    const local_br: ?[]u8 = if (std.mem.startsWith(u8, raw_src, "refs/heads/"))
                        try repo.allocator.dupe(u8, raw_src["refs/heads/".len..])
                    else
                        null;
                    break :blk .{ .dst = dst, .local_branch = local_br };
                } else {
                    const head_candidate = try repo.allocator.print("refs/heads/{s}", .{raw_src});
                    errdefer repo.allocator.free(head_candidate);
                    if (try refExists(repo, head_candidate)) {
                        const local_br = try repo.allocator.dupe(u8, raw_src);
                        break :blk .{ .dst = head_candidate, .local_branch = local_br };
                    }
                    repo.allocator.free(head_candidate);
                    const tag_candidate = try repo.allocator.print("refs/tags/{s}", .{raw_src});
                    errdefer repo.allocator.free(tag_candidate);
                    if (try refExists(repo, tag_candidate)) {
                        break :blk .{ .dst = tag_candidate, .local_branch = null };
                    }
                    repo.allocator.free(tag_candidate);
                    const dst = try repo.allocator.print("refs/heads/{s}", .{raw_src});
                    break :blk .{ .dst = dst, .local_branch = null };
                }
            };
            errdefer {
                repo.allocator.free(resolved.dst);
                if (resolved.local_branch) |b| repo.allocator.free(b);
            }
            if (!Repo.validRef(resolved.dst)) return error.InvalidRef;
            for (specs.items) |existing| {
                if (std.mem.eql(u8, existing.dst, resolved.dst)) return error.InvalidRefspec;
            }
            try specs.append(repo.allocator, .{
                .dst = resolved.dst,
                .local_branch = resolved.local_branch,
                .new_oid = new_oid,
                .old_oid = zero_oid,
                .up_to_date = false,
            });
        }
    }

    const base = std.mem.trimEnd(u8, url, "/");
    var client: std.http.Client = .{ .allocator = repo.allocator, .io = repo.io };
    defer client.deinit();

    const advertise_url = try repo.allocator.print("{s}/info/refs?service=git-receive-pack", .{base});
    defer repo.allocator.free(advertise_url);
    const advertised = try request(&client, repo.allocator, advertise_url, null, max_advertisement_bytes);
    defer repo.allocator.free(advertised);
    const remote_refs = try advertisement(repo.allocator, advertised);
    defer repo.allocator.free(remote_refs);

    var updates_needed: usize = 0;
    for (specs.items) |*spec| {
        var old_oid = zero_oid;
        for (remote_refs) |ref| {
            if (std.mem.eql(u8, ref.name, spec.dst)) {
                old_oid = ref.oid;
                break;
            }
        }
        spec.old_oid = old_oid;
        if (std.mem.eql(u8, &old_oid, &spec.new_oid)) {
            spec.up_to_date = true;
            continue;
        }
        if (!std.mem.eql(u8, &old_oid, &zero_oid)) {
            if (!try repo.hasObject(old_oid)) return error.NonFastForward;
            if (!try graph.contains(repo, old_oid, spec.new_oid)) return error.NonFastForward;
        }
        updates_needed += 1;
    }

    if (opts.dry_run) return;

    if (updates_needed > 0) {
        const oids = try collectPushObjects(repo, specs.items, remote_refs);
        defer repo.allocator.free(oids);
        const pack_bytes = try buildPack(repo, oids, repo.allocator);
        defer repo.allocator.free(pack_bytes);

        const report_status = try capability(advertised, "report-status");
        var body: std.Io.Writer.Allocating = .init(repo.allocator);
        defer body.deinit();

        var expected_refs: [max_push_refspecs][]const u8 = @splat("");
        var expected_count: usize = 0;
        var first_cmd = true;
        for (specs.items) |spec| {
            if (spec.up_to_date) continue;
            var line_buf: [4352]u8 = undefined;
            const line = if (first_cmd and report_status)
                try std.mem.print(&line_buf, "{s} {s} {s}\x00report-status\n", .{
                    objects.formatOid(spec.old_oid),
                    objects.formatOid(spec.new_oid),
                    spec.dst,
                })
            else
                try std.mem.print(&line_buf, "{s} {s} {s}\n", .{
                    objects.formatOid(spec.old_oid),
                    objects.formatOid(spec.new_oid),
                    spec.dst,
                });
            try packet(&body.writer, line);
            expected_refs[expected_count] = spec.dst;
            expected_count += 1;
            first_cmd = false;
        }
        try body.writer.writeAll("0000");
        try body.writer.writeAll(pack_bytes);

        const receive_url = try repo.allocator.print("{s}/git-receive-pack", .{base});
        defer repo.allocator.free(receive_url);
        const response = try requestWithContentType(
            &client,
            repo.allocator,
            receive_url,
            body.written(),
            "application/x-git-receive-pack-request",
            max_status_bytes,
        );
        defer repo.allocator.free(response);
        if (report_status) {
            try parseReceivePackStatus(response, expected_refs[0..expected_count]);
        }
    }

    if (named_remote) |remote_name| {
        for (specs.items) |spec| {
            if (std.mem.startsWith(u8, spec.dst, "refs/heads/")) {
                const remote_ref = try repo.allocator.print("refs/remotes/{s}/{s}", .{ remote_name, spec.dst["refs/heads/".len..] });
                defer repo.allocator.free(remote_ref);
                var oid_buf: [41]u8 = undefined;
                try repo.write(remote_ref, try std.mem.print(&oid_buf, "{s}\n", .{objects.formatOid(spec.new_oid)}));
            }
            if (opts.set_upstream) {
                if (spec.local_branch) |br| {
                    try setBranchUpstream(repo, br, remote_name, spec.dst);
                }
            }
        }
    }
}

test "ls-remote filter handles heads, tags, and ref patterns" {
    const empty_patterns: []const []const u8 = &.{};
    try std.testing.expect(matchesLsRemoteFilter("HEAD", false, false, empty_patterns));
    try std.testing.expect(matchesLsRemoteFilter("refs/heads/main", true, false, empty_patterns));
    try std.testing.expect(!matchesLsRemoteFilter("refs/tags/v1.0", true, false, empty_patterns));
    try std.testing.expect(matchesLsRemoteFilter("refs/tags/v1.0", false, true, empty_patterns));
    try std.testing.expect(!matchesLsRemoteFilter("refs/heads/main", false, true, empty_patterns));
    try std.testing.expect(matchesLsRemoteFilter("refs/heads/main", true, true, empty_patterns));
    try std.testing.expect(matchesLsRemoteFilter("refs/tags/v1.0", true, true, empty_patterns));
    try std.testing.expect(!matchesLsRemoteFilter("HEAD", true, true, empty_patterns));

    const patterns = [_][]const u8{ "refs/heads/main", "v1.0" };
    try std.testing.expect(matchesLsRemoteFilter("refs/heads/main", true, false, &patterns));
    try std.testing.expect(!matchesLsRemoteFilter("refs/heads/dev", true, false, &patterns));
    try std.testing.expect(matchesLsRemoteFilter("refs/tags/v1.0", false, true, &patterns));
    try std.testing.expect(!matchesLsRemoteFilter("refs/tags/ev1.0", false, true, &patterns));
}

test "advertisement skips empty-repo capabilities line" {
    const adv =
        "001f# service=git-receive-pack\n" ++
        "0000" ++
        "004b0000000000000000000000000000000000000000 capabilities^{}\x00report-status\n" ++
        "0000";
    const refs = try advertisement(std.testing.allocator, adv);
    defer std.testing.allocator.free(refs);
    try std.testing.expectEqual(@as(usize, 0), refs.len);
    try std.testing.expect(try capability(adv, "report-status"));
}

test "parseReceivePackStatus validates unpack and ref statuses" {
    const ok_resp = "000eunpack ok\n0017ok refs/heads/main\n0000";
    try parseReceivePackStatus(ok_resp, &.{"refs/heads/main"});

    const ng_resp = "000eunpack ok\n0028ng refs/heads/main non-fast-forward\n0000";
    try std.testing.expectError(error.PushRejected, parseReceivePackStatus(ng_resp, &.{"refs/heads/main"}));

    const bad_unpack = "0014unpack bad pack\n0000";
    try std.testing.expectError(error.PushRejected, parseReceivePackStatus(bad_unpack, &.{"refs/heads/main"}));

    const missing_ref = "000eunpack ok\n0000";
    try std.testing.expectError(error.PushRejected, parseReceivePackStatus(missing_ref, &.{"refs/heads/main"}));
}

test "setBranchUpstream writes and updates branch tracking config" {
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

    try repo.write("config", "[remote \"origin\"]\n\turl = http://127.0.0.1/repo.git\n");
    try setBranchUpstream(repo, "main", "origin", "refs/heads/main");
    {
        const cfg = try repo.read("config");
        defer allocator.free(cfg);
        try std.testing.expectEqualStrings("origin", config_file.value(cfg, "branch \"main\"", "remote") orelse return error.MissingValue);
        try std.testing.expectEqualStrings("refs/heads/main", config_file.value(cfg, "branch \"main\"", "merge") orelse return error.MissingValue);
    }
    try setBranchUpstream(repo, "main", "upstream", "refs/heads/release");
    {
        const cfg = try repo.read("config");
        defer allocator.free(cfg);
        try std.testing.expectEqualStrings("upstream", config_file.value(cfg, "branch \"main\"", "remote") orelse return error.MissingValue);
        try std.testing.expectEqualStrings("refs/heads/release", config_file.value(cfg, "branch \"main\"", "merge") orelse return error.MissingValue);
        try std.testing.expectEqualStrings("http://127.0.0.1/repo.git", config_file.value(cfg, "remote \"origin\"", "url") orelse return error.MissingValue);
    }
}

test "buildPack writes canonical pack v2 and round-trips through pack decoding" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var src_tmp = std.testing.tmpDir(.{});
    defer src_tmp.cleanup();
    try src_tmp.dir.createDir(io, ".git", .default_dir);
    const src_dir = try src_tmp.dir.openDir(io, ".", .{ .iterate = true });
    defer src_dir.close(io);
    const src_git = try src_dir.openDir(io, ".git", .{ .iterate = true });
    defer src_git.close(io);
    const src_common = try src_git.openDir(io, ".", .{ .iterate = true });
    defer src_common.close(io);
    const src_packs = try allocator.create(pack.Cache);
    src_packs.* = .init;
    defer {
        src_packs.deinit(allocator, io);
        allocator.destroy(src_packs);
    }
    const src_repo: Repo = .{
        .allocator = allocator,
        .io = io,
        .dir = src_dir,
        .git = src_git,
        .common = src_common,
        .packs = src_packs,
    };

    const empty_blob_oid = try src_repo.storeObject(.blob, "");
    const small_blob_oid = try src_repo.storeObject(.blob, "hello packfile v2\n");
    const large_data = try allocator.alloc(u8, 70000);
    defer allocator.free(large_data);
    for (large_data, 0..) |*b, idx| b.* = @truncate(idx);
    const large_blob_oid = try src_repo.storeObject(.blob, large_data);

    var tree_buf: [64]u8 = undefined;
    const tree_prefix = try std.mem.print(&tree_buf, "100644 hello.txt\x00", .{});
    var tree_bytes: [64]u8 = undefined;
    @memcpy(tree_bytes[0..tree_prefix.len], tree_prefix);
    @memcpy(tree_bytes[tree_prefix.len..][0..20], &small_blob_oid);
    const tree_oid = try src_repo.storeObject(.tree, tree_bytes[0 .. tree_prefix.len + 20]);

    var commit_buf: [256]u8 = undefined;
    const commit_data = try std.mem.print(
        &commit_buf,
        "tree {s}\nauthor Test <t@example.com> 1700000000 +0000\ncommitter Test <t@example.com> 1700000000 +0000\n\ninitial\n",
        .{objects.formatOid(tree_oid)},
    );
    const commit_oid = try src_repo.storeObject(.commit, commit_data);

    const oids = [_]objects.Oid{ empty_blob_oid, small_blob_oid, large_blob_oid, tree_oid, commit_oid };
    const pack_bytes = try buildPack(src_repo, &oids, allocator);
    defer allocator.free(pack_bytes);

    try std.testing.expect(pack_bytes.len >= 32);
    try std.testing.expectEqualStrings("PACK", pack_bytes[0..4]);
    try std.testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, pack_bytes[4..8], .big));
    try std.testing.expectEqual(@as(u32, oids.len), std.mem.readInt(u32, pack_bytes[8..12], .big));

    var expected_trailer: objects.Oid = undefined;
    std.crypto.hash.Sha1.hash(pack_bytes[0 .. pack_bytes.len - 20], &expected_trailer, .{});
    try std.testing.expectEqualSlices(u8, &expected_trailer, pack_bytes[pack_bytes.len - 20 ..]);

    var dst_tmp = std.testing.tmpDir(.{});
    defer dst_tmp.cleanup();
    try dst_tmp.dir.createDir(io, ".git", .default_dir);
    const dst_dir = try dst_tmp.dir.openDir(io, ".", .{ .iterate = true });
    defer dst_dir.close(io);
    const dst_git = try dst_dir.openDir(io, ".git", .{ .iterate = true });
    defer dst_git.close(io);
    const dst_common = try dst_git.openDir(io, ".", .{ .iterate = true });
    defer dst_common.close(io);
    const dst_packs = try allocator.create(pack.Cache);
    dst_packs.* = .init;
    defer {
        dst_packs.deinit(allocator, io);
        allocator.destroy(dst_packs);
    }
    const dst_repo: Repo = .{
        .allocator = allocator,
        .io = io,
        .dir = dst_dir,
        .git = dst_git,
        .common = dst_common,
        .packs = dst_packs,
    };

    try importPack(dst_repo, pack_bytes, false);

    const decoded_empty = try dst_repo.object(empty_blob_oid);
    defer allocator.free(decoded_empty.data);
    try std.testing.expectEqual(objects.Kind.blob, decoded_empty.kind);
    try std.testing.expectEqualStrings("", decoded_empty.data);

    const decoded_small = try dst_repo.object(small_blob_oid);
    defer allocator.free(decoded_small.data);
    try std.testing.expectEqual(objects.Kind.blob, decoded_small.kind);
    try std.testing.expectEqualStrings("hello packfile v2\n", decoded_small.data);

    const decoded_large = try dst_repo.object(large_blob_oid);
    defer allocator.free(decoded_large.data);
    try std.testing.expectEqual(objects.Kind.blob, decoded_large.kind);
    try std.testing.expectEqualSlices(u8, large_data, decoded_large.data);

    const decoded_commit = try dst_repo.object(commit_oid);
    defer allocator.free(decoded_commit.data);
    try std.testing.expectEqual(objects.Kind.commit, decoded_commit.kind);
    try std.testing.expectEqualStrings(commit_data, decoded_commit.data);
}
