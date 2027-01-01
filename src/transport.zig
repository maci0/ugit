// SPDX-License-Identifier: GPL-3.0-only
//! Git smart HTTP v0 transport with certificate verification through std.http.
const std = @import("std");
const builtin = @import("builtin");
const config_file = @import("config.zig");
const graph = @import("graph.zig");
const Repo = @import("Repo.zig");
const objects = @import("objects.zig");
const pack = @import("pack.zig");
const sha1 = @import("sha1.zig");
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

    const entries = try repo.allocator.alloc(IndexEntry, count_usize);
    defer repo.allocator.free(entries);
    var fanout: [256]u32 = @splat(0);
    for (records, entries) |record, *entry| {
        const oid = record.oid orelse return error.MissingDeltaBase;
        const offset = std.math.cast(u32, record.offset) orelse return error.PackTooLarge;
        entry.* = .{ .oid = oid, .offset = offset, .crc = record.crc };
        fanout[oid[0]] += 1;
    }
    try installPack(repo, bytes, digest, entries, &fanout, promisor, null, null);
}

const IndexEntry = struct { oid: objects.Oid, offset: u32, crc: u32 };

fn indexEntryLess(_: void, a: IndexEntry, b: IndexEntry) bool {
    return std.mem.order(u8, &a.oid, &b.oid) == .lt;
}

/// Caller supplies matching fanout counts computed from entries and equal-sized output storage.
fn sortIndexByFanout(entries: []IndexEntry, fanout: *const [256]u32, sorted: []IndexEntry) void {
    var positions: [256]usize = @splat(0);
    var start: usize = 0;
    for (fanout, &positions) |count, *position| {
        position.* = start;
        start += count;
    }
    for (entries) |*entry| {
        const position = &positions[entry.oid[0]];
        sorted[position.*] = entry.*;
        position.* += 1;
    }
    start = 0;
    for (positions) |end| {
        sortIndexBucket(sorted[start..end], entries[start..end]);
        start = end;
    }
}

fn sortIndexBucket(entries: []IndexEntry, scratch: []IndexEntry) void {
    const min_second_byte_sort_entries = 128;
    if (entries.len < min_second_byte_sort_entries) {
        std.mem.sort(IndexEntry, entries, {}, indexEntryLess);
        return;
    }

    var counts: [256]usize = @splat(0);
    for (entries) |*entry| counts[entry.oid[1]] += 1;
    var positions: [256]usize = @splat(0);
    var start: usize = 0;
    for (counts, &positions) |count, *position| {
        position.* = start;
        start += count;
    }
    for (entries) |*entry| {
        const position = &positions[entry.oid[1]];
        scratch[position.*] = entry.*;
        position.* += 1;
    }
    start = 0;
    for (positions) |end| {
        if (end - start > 1) std.mem.sort(IndexEntry, scratch[start..end], {}, indexEntryLess);
        start = end;
    }
    @memcpy(entries, scratch);
}

fn installPack(
    repo: Repo,
    bytes: []const u8,
    digest: objects.Oid,
    entries: []IndexEntry,
    fanout: *const [256]u32,
    promisor: bool,
    parallel_sync: ?std.Io,
    staged_pack: ?*std.Io.File.Atomic,
) !void {
    const min_fanout_sort_entries = 4096;
    const grouped = if (entries.len >= min_fanout_sort_entries)
        repo.allocator.alloc(IndexEntry, entries.len) catch null
    else
        null;
    defer if (grouped) |sorted| repo.allocator.free(sorted);
    const ordered = if (grouped) |sorted| blk: {
        sortIndexByFanout(entries, fanout, sorted);
        break :blk sorted;
    } else blk: {
        std.mem.sort(IndexEntry, entries, {}, indexEntryLess);
        break :blk entries;
    };
    const entry_bytes = @sizeOf(objects.Oid) + @sizeOf(u32) * 2;
    const index_overhead = 8 + @sizeOf([256]u32) + @sizeOf(objects.Oid) * 2;
    const index_len = try std.math.add(usize, index_overhead, try std.math.mul(usize, entries.len, entry_bytes));
    var index = try std.Io.Writer.Allocating.initCapacity(repo.allocator, index_len);
    defer index.deinit();
    try index.writer.writeAll("\xfftOc\x00\x00\x00\x02");
    var cumulative: u32 = 0;
    for (fanout) |value| {
        cumulative += value;
        try index.writer.writeInt(u32, cumulative, .big);
    }
    for (ordered) |entry| try index.writer.writeAll(&entry.oid);
    for (ordered) |entry| try index.writer.writeInt(u32, entry.crc, .big);
    for (ordered) |entry| try index.writer.writeInt(u32, entry.offset, .big);
    try index.writer.writeAll(&digest);
    const index_digest = sha1.Sha1.hash(index.written());
    try index.writer.writeAll(&index_digest);
    const hex = objects.formatOid(digest);
    var name_buffer: [80]u8 = undefined;
    var index_name_buffer: [80]u8 = undefined;
    const pack_path = try std.mem.print(&name_buffer, "objects/pack/pack-{s}.pack", .{hex});
    const index_path = try std.mem.print(&index_name_buffer, "objects/pack/pack-{s}.idx", .{hex});
    if (staged_pack) |staged| {
        try repo.publishStagedGcPack(staged, pack_path["objects/pack/".len..], index_path, index.written(), parallel_sync orelse repo.io);
    } else {
        try repo.writePackPair(pack_path, bytes, index_path, index.written(), parallel_sync);
    }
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
        try writeStoredZlibBlock(writer, "", true);
    } else {
        var offset: usize = 0;
        while (offset < data.len) {
            const chunk_len = @min(data.len - offset, 65535);
            const is_final = chunk_len == data.len - offset;
            const slice = data[offset..][0..chunk_len];
            try writeStoredZlibBlock(writer, slice, is_final);
            adler = zlib.adler32Update(adler, slice);
            offset += chunk_len;
        }
    }
    try writer.writeInt(u32, adler, .big);
}

/// Builds a canonical Git packfile v2 containing `oids` with SHA-1 trailer.
/// Caller frees the returned bytes with `allocator`.
fn buildPack(
    repo: Repo,
    oids: []const objects.Oid,
    allocator: std.mem.Allocator,
) ![]u8 {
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
        try writePackObject(&out.writer, obj);
        if (out.written().len > pack.max_pack_bytes - 20) return error.PackTooLarge;
    }
    var digest: objects.Oid = undefined;
    std.crypto.hash.Sha1.hash(out.written(), &digest, .{});
    try out.writer.writeAll(&digest);
    return out.toOwnedSlice();
}

fn writePackObject(writer: *std.Io.Writer, obj: Repo.Object) !void {
    try writePackObjectHeader(writer, obj);
    try writeZlibStored(writer, obj.data);
}

fn writePackObjectHeader(writer: *std.Io.Writer, obj: Repo.Object) !void {
    const kind_code: u8 = switch (obj.kind) {
        .commit => 1,
        .tree => 2,
        .blob => 3,
        .tag => 4,
    };
    try writePackEntryHeader(writer, kind_code, obj.data.len);
}

fn writePackEntryHeader(writer: *std.Io.Writer, kind_code: u8, size: usize) !void {
    var size_rem: u64 = size;
    var first: u8 = (kind_code << 4) | @as(u8, @truncate(size_rem & 0x0f));
    size_rem >>= 4;
    if (size_rem != 0) first |= 0x80;
    try writer.writeByte(first);
    while (size_rem != 0) {
        var next_byte: u8 = @truncate(size_rem & 0x7f);
        size_rem >>= 7;
        if (size_rem != 0) next_byte |= 0x80;
        try writer.writeByte(next_byte);
    }
}

const gc_min_compressed_capacity: usize = 64 * 1024;
const deflate_max_match: usize = 258;

const FixedBitWriter = struct {
    writer: *std.Io.Writer,
    pending: u64 = 0,
    count: u6 = 0,

    fn write(self: *FixedBitWriter, bits: u32, length: u5) !void {
        self.pending |= @as(u64, bits) << self.count;
        self.count += length;
        while (self.count >= 8) : (self.count -= 8) {
            try self.writer.writeByte(@truncate(self.pending));
            self.pending >>= 8;
        }
    }

    fn repeatMatches(self: *FixedBitWriter, code: RepeatCode, count: usize) !void {
        const group_len = 8;
        if (count < group_len * 4) {
            for (0..count) |_| try self.write(code.bits, code.length);
            return;
        }

        // Eight codes end at the starting bit offset. The first group consumes
        // earlier pending bits; subsequent groups all begin with the same bits.
        for (0..group_len) |_| try self.write(code.bits, code.length);
        var pattern_buffer: [26]u8 = undefined;
        var pattern_writer = std.Io.Writer.fixed(&pattern_buffer);
        var pattern_bits: FixedBitWriter = .{
            .writer = &pattern_writer,
            .pending = self.pending,
            .count = self.count,
        };
        for (0..group_len) |_| try pattern_bits.write(code.bits, code.length);
        const pattern = pattern_writer.buffered();
        const groups = count / group_len - 1;
        const total = try std.math.mul(usize, groups, pattern.len);
        const dest = try self.writer.writableSlice(total);
        @memcpy(dest[0..pattern.len], pattern);
        var initialized = pattern.len;
        while (initialized < dest.len) {
            const copy_len = @min(initialized, dest.len - initialized);
            @memcpy(dest[initialized..][0..copy_len], dest[0..copy_len]);
            initialized += copy_len;
        }
        self.pending = pattern_bits.pending;
        self.count = pattern_bits.count;
        for (0..count % group_len) |_| try self.write(code.bits, code.length);
    }

    fn literal(self: *FixedBitWriter, byte: u8) !void {
        if (byte < 144) {
            try self.write(@bitReverse(@as(u8, 0x30) + byte), 8);
        } else {
            try self.write(@bitReverse(@as(u9, 0x190) + (byte - 144)), 9);
        }
    }
};

const max_repeat_distance: usize = 32;
const max_sampled_repeat_distance: usize = 256;
const deflate_max_distance: usize = 32768;
const standard_repeat_candidates: u32 = 0x0000808b; // Distances 1, 2, 4, 8 and 16.

const RepeatCode = struct {
    bits: u32,
    length: u5,
};

const DeflateDistance = struct {
    symbol: u5,
    extra: u32,
    extra_len: u4,
};

fn deflateDistance(offset: u15) DeflateDistance {
    const shift: u4 = if (offset < 4) 0 else 14 - @as(u4, @clz(offset)) - 1;
    const symbol: u5 = @truncate(if (offset < 4) offset else (@as(u15, shift) + 1) * 2 + ((offset >> shift) & 1));
    return .{
        .symbol = symbol,
        .extra = offset & ((@as(u15, 1) << shift) - 1),
        .extra_len = shift,
    };
}

// Fixed DEFLATE length symbol 285 followed by the distance code and extra bits.
fn repeatCode(offset: u15) RepeatCode {
    const code = deflateDistance(offset);
    return .{
        .bits = 0xa3 | (@as(u32, @bitReverse(code.symbol)) << 8) | (code.extra << 13),
        .length = 13 + @as(u5, code.extra_len),
    };
}

const repeat_codes = blk: {
    var codes: [max_sampled_repeat_distance]RepeatCode = undefined;
    for (&codes, 0..) |*entry, offset| entry.* = repeatCode(@intCast(offset));
    break :blk codes;
};

fn runLength(comptime uniform: bool, bytes: []const u8, earlier: []const u8) usize {
    const limit = if (uniform) bytes.len else @min(bytes.len, earlier.len);
    var cursor: usize = 0;
    while (limit - cursor >= 16) : (cursor += 16) {
        const block: @Vector(16, u8) = bytes[cursor..][0..16].*;
        const source: @Vector(16, u8) = if (uniform) @splat(earlier[0]) else earlier[cursor..][0..16].*;
        if (!@reduce(.And, block == source)) break;
    }
    while (cursor < limit and bytes[cursor] == earlier[if (uniform) 0 else cursor]) : (cursor += 1) {}
    return cursor;
}

const RepeatedMatch = struct {
    distance: usize,
    length: usize,
};

fn findRepeatedMatch(data: []const u8, offset: usize, candidates: u32, sampled_distances: []const usize) ?RepeatedMatch {
    if (offset > data.len or data.len - offset < deflate_max_match) return null;
    const remaining = data[offset..];
    if (offset > 0) {
        const byte = data[offset - 1];
        if (remaining[deflate_max_match - 1] == byte and std.mem.allEqual(u8, remaining[0..deflate_max_match], byte)) {
            return .{
                .distance = 1,
                .length = deflate_max_match + runLength(true, remaining[deflate_max_match..], data[offset - 1 .. offset]),
            };
        }
    }
    var pending = candidates & ~@as(u32, 1);
    while (pending != 0) : (pending &= pending - 1) {
        const back: usize = @as(usize, @ctz(pending)) + 1;
        if (offset < back) continue;
        const earlier = data[offset - back ..][0..remaining.len];
        if (remaining[deflate_max_match - 1] != earlier[deflate_max_match - 1] or
            !std.mem.eql(u8, remaining[0..deflate_max_match], earlier[0..deflate_max_match])) continue;
        return .{
            .distance = back,
            .length = deflate_max_match + runLength(false, remaining[deflate_max_match..], earlier[deflate_max_match..]),
        };
    }
    for (sampled_distances) |back| {
        if (offset < back) continue;
        const earlier = data[offset - back ..][0..remaining.len];
        if (remaining[deflate_max_match - 1] != earlier[deflate_max_match - 1] or
            !std.mem.eql(u8, remaining[0..deflate_max_match], earlier[0..deflate_max_match])) continue;
        return .{
            .distance = back,
            .length = deflate_max_match + runLength(false, remaining[deflate_max_match..], earlier[deflate_max_match..]),
        };
    }
    return null;
}

fn adlerRepeated(adler: u32, byte: u8, len: usize) u32 {
    const modulus = 65521;
    // The triangular sum has period 2 * modulus. Reducing first bounds every product.
    const n: u64 = len % (2 * modulus);
    const a: u64 = adler & 0xffff;
    const b: u64 = adler >> 16;
    const value: u64 = byte;
    const next_a = (a + value * n) % modulus;
    const next_b = (b + n * a + (value * n * (n + 1)) / 2) % modulus;
    return @truncate((next_b << 16) | next_a);
}

fn adlerPattern(adler: u32, pattern: []const u8, length: usize) u32 {
    const modulus = 65521;
    const width = pattern.len;
    if (width == 0 or width > deflate_max_distance) return adler;
    // Reducing by twice the modulus also preserves the triangular sum for complete cycles.
    const cycles: u64 = (length / width) % (2 * modulus);
    const a: u64 = adler & 0xffff;
    const b: u64 = adler >> 16;
    var sum: u64 = 0;
    var weighted: u64 = 0;
    for (pattern) |byte| {
        sum += byte;
        weighted += sum;
    }
    // Even before reduction, cycles * width cannot exceed the object size bound.
    const preceding_cycles = cycles * (cycles + 1) / 2 - cycles;
    const next_a = (a + cycles * sum) % modulus;
    const next_b = (b + cycles * (a * width + weighted) + preceding_cycles * width * sum) % modulus;
    const combined: u32 = @truncate((next_b << 16) | next_a);
    return zlib.adler32Update(combined, pattern[0 .. length % width]);
}

fn encodeRepeatedRuns(data: []const u8, candidates: u32, sampled_distances: []const usize, writer: *std.Io.Writer) !void {
    try writer.writeAll(&.{ 0x78, 0x01 });
    var bits: FixedBitWriter = .{ .writer = writer };
    try bits.write(0b011, 3); // Final fixed-Huffman block.
    var adler: u32 = 1;
    var literal_start: usize = 0;
    var cursor: usize = 0;
    while (cursor < data.len) {
        const match = findRepeatedMatch(data, cursor, candidates, sampled_distances) orelse {
            try bits.literal(data[cursor]);
            cursor += 1;
            continue;
        };
        const back = match.distance;
        const offset = back - 1;
        const code = if (offset < repeat_codes.len) repeat_codes[offset] else repeatCode(std.math.cast(u15, offset) orelse return error.InvalidMatchDistance);
        try bits.repeatMatches(code, match.length / deflate_max_match);
        const match_end = cursor + match.length;
        for (data[match_end - match.length % deflate_max_match .. match_end]) |literal| try bits.literal(literal);
        adler = zlib.adler32Update(adler, data[literal_start..cursor]);
        adler = if (match.distance == 1)
            adlerRepeated(adler, data[cursor - 1], match.length)
        else
            adlerPattern(adler, data[cursor - back .. cursor], match.length);
        cursor = match_end;
        literal_start = cursor;
    }
    adler = zlib.adler32Update(adler, data[literal_start..]);
    try bits.write(0, 7); // End of block.
    if (bits.count != 0) try writer.writeByte(@truncate(bits.pending));
    try writer.writeInt(u32, adler, .big);
}

const RepeatSamples = struct {
    const max_samples: usize = 5;
    short_mask: u32 = 0,
    long: [max_samples]usize = @splat(0),
    long_count: usize = 0,
    seed_bytes: usize = 0,
    has_wide_distance: bool = false,
};

fn sampleRepeatDistance(window: []const u8, allow_wide: bool) ?usize {
    const anchor_len = 64;
    const anchor = window[0..anchor_len];
    for (1..max_sampled_repeat_distance + 1) |distance| {
        if (anchor[0] == window[distance] and
            std.mem.eql(u8, anchor, window[distance..][0..anchor_len])) return distance;
    }
    if (!allow_wide) return null;
    const start = max_sampled_repeat_distance + 1;
    const offset = std.mem.find(u8, window[start..], anchor) orelse return null;
    return start + offset;
}

fn sampleRepeats(data: []const u8) RepeatSamples {
    const min_wide_sample_bytes = 256 * 1024;
    const allow_wide = data.len >= min_wide_sample_bytes;
    const window_len = 64 + if (allow_wide) deflate_max_distance else max_sampled_repeat_distance;
    var samples: RepeatSamples = .{};
    if (data.len < window_len) return samples;
    const step = (data.len - window_len) / (RepeatSamples.max_samples - 1);
    for (0..RepeatSamples.max_samples) |index| {
        const window = data[index * step ..][0..window_len];
        const distance = sampleRepeatDistance(window, allow_wide) orelse continue;
        if (distance <= max_repeat_distance) {
            const bit = std.math.cast(u5, distance - 1) orelse continue;
            samples.short_mask |= @as(u32, 1) << bit;
            continue;
        }
        if (std.mem.findScalar(usize, samples.long[0..samples.long_count], distance) != null) continue;
        if (samples.long_count >= samples.long.len) break;
        samples.long[samples.long_count] = distance;
        samples.long_count += 1;
        if (distance > max_sampled_repeat_distance) {
            samples.has_wide_distance = true;
            samples.seed_bytes += distance * 2;
        }
    }
    return samples;
}

fn uniformRunPrefix(data: []const u8) ?usize {
    const probe = 256;
    if (data.len <= probe) return null;
    const byte = data[data.len - 1];
    var start: usize = probe;
    while (start > 0 and data[start - 1] == byte) : (start -= 1) {}
    if (start == probe) return null;
    const tail = data[probe..];
    if (runLength(true, tail, data[data.len - 1 ..]) != tail.len) return null;
    return start + 1; // Keep the first repeated byte as the dictionary seed.
}

fn writeStoredZlibBlock(writer: *std.Io.Writer, data: []const u8, final: bool) !void {
    try writer.writeByte(if (final) 1 else 0);
    try writeStoredZlibBlockBody(writer, data);
}

fn writeStoredZlibBlockBody(writer: *std.Io.Writer, data: []const u8) !void {
    const size = std.math.cast(u16, data.len) orelse return error.Overflow;
    try writer.writeInt(u16, size, .little);
    try writer.writeInt(u16, ~size, .little);
    try writer.writeAll(data);
}

const GcPeriodicRun = struct {
    prefix: usize,
    length: usize,
};

fn periodicRun(data: []const u8, distance: usize, comptime min_matches: usize) ?GcPeriodicRun {
    const probe = 256;
    if (data.len < distance + probe + deflate_max_match * min_matches) return null;
    var start: usize = probe;
    while (start > 0 and data[distance + start - 1] == data[start - 1]) : (start -= 1) {}
    if (start == probe) return null;
    const tail = data[distance + probe ..];
    const run = runLength(false, tail, data[probe..]);
    if (tail.len - run > probe) return null;
    return .{ .prefix = distance + start, .length = probe - start + run };
}

fn writeShortUniformMatch(bits: *FixedBitWriter, length: usize) !void {
    if (length < 3 or length >= deflate_max_match) return error.InvalidMatchLength;
    const value: u8 = @truncate(length - 3);
    const extra: u3 = if (value < 8) 0 else @truncate(5 - @clz(value));
    const symbol = if (extra == 0) value + 1 else (@as(u8, extra) + 1) * 4 + ((value >> extra) & 3) + 1;
    if (symbol < 24) {
        try bits.write(@bitReverse(symbol) >> 1, 7);
    } else {
        try bits.write(@bitReverse(0xc0 + symbol - 24), 8);
    }
    try bits.write(value & ((@as(u8, 1) << extra) - 1), extra);
    try bits.write(0, 5); // Distance one.
}

fn encodeSingleDistanceRun(
    data: []const u8,
    prefix: usize,
    run_len: usize,
    distance: usize,
    code: DeflateDistance,
    writer: *std.Io.Writer,
) !void {
    try writer.writeAll(&.{ 0x78, 0x01 });
    try writeStoredZlibBlock(writer, data[0..prefix], false);
    var bits: FixedBitWriter = .{ .writer = writer };
    const matches = run_len / deflate_max_match;
    const remainder = run_len % deflate_max_match;
    var matched_bytes = matches * deflate_max_match;
    if (distance == 1 and matches <= 6) {
        try bits.write(0b010, 3); // Nonfinal fixed-Huffman block.
        try bits.repeatMatches(repeat_codes[0], matches);
        if (remainder >= 3) {
            try writeShortUniformMatch(&bits, remainder);
            matched_bytes += remainder;
        }
        try bits.write(0, 7); // End of block.
    } else {
        try bits.write(0b100, 3); // Nonfinal dynamic-Huffman block.
        try bits.write(29, 5); // 286 literal/length codes.
        try bits.write(code.symbol, 5); // Only the selected distance has a code.
        try bits.write(14, 4); // 18 code-length code lengths in DEFLATE order.
        const code_lengths = [_]u8{ 0, 0, 1, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2 };
        for (code_lengths) |length| try bits.write(length, 3);

        // Code-length symbol 18 has code 0. Symbol 1 has reversed code 11.
        // 256 zero lengths precede end-of-block, and 28 separate it from length 258.
        try bits.write(0, 1);
        try bits.write(138 - 11, 7);
        try bits.write(0, 1);
        try bits.write(118 - 11, 7);
        try bits.write(0b11, 2);
        try bits.write(0, 1);
        try bits.write(28 - 11, 7);
        try bits.write(0b11, 2); // Length 258 gets code 1.
        if (code.symbol >= 11) {
            try bits.write(0, 1);
            try bits.write(@as(u32, code.symbol) - 11, 7);
        } else {
            for (0..code.symbol) |_| try bits.write(0b01, 2); // Reversed code for a zero length.
        }
        try bits.write(0b11, 2); // The selected distance gets code 0.
        try bits.repeatMatches(.{ .bits = 1 | (code.extra << 2), .length = 2 + @as(u5, code.extra_len) }, matches);
        try bits.write(0, 1); // End of block.
    }
    try bits.write(0b001, 3); // Final stored block header precedes byte alignment.
    if (bits.count != 0) try writer.writeByte(@truncate(bits.pending));
    const tail = data[prefix + matched_bytes ..];
    try writeStoredZlibBlockBody(writer, tail);
    const prefix_adler = zlib.adler32Update(1, data[0..prefix]);
    const run_adler = if (distance == 1)
        adlerRepeated(prefix_adler, data[prefix - 1], matched_bytes)
    else
        adlerPattern(prefix_adler, data[prefix - distance .. prefix], matched_bytes);
    try writer.writeInt(u32, zlib.adler32Update(run_adler, tail), .big);
}

fn compressPeriodicRun(
    allocator: std.mem.Allocator,
    data: []const u8,
    prefix: usize,
    length: usize,
    distance: usize,
    output: *std.ArrayList(u8),
) !?[]const u8 {
    const code = deflateDistance(std.math.cast(u15, distance - 1) orelse return null);
    // The two stored blocks, the dynamic header, and alignment cost less than 64 bytes.
    const bytes_for_matches = (length / deflate_max_match) * (2 + @as(usize, code.extra_len)) / 8;
    const tail_len = data.len - prefix - length + length % deflate_max_match;
    const capacity = prefix + bytes_for_matches + tail_len + 64;
    try output.ensureTotalCapacityPrecise(allocator, capacity);
    var writer = std.Io.Writer.fixed(output.allocatedSlice()[0..capacity]);
    encodeSingleDistanceRun(data, prefix, length, distance, code, &writer) catch return null;
    return writer.buffered();
}

fn smallUniformRun(data: []const u8) ?GcPeriodicRun {
    const probe = 256;
    const min_run = 512;
    if (data.len < probe + min_run) return null;
    const byte = data[probe];
    if (data[probe + min_run - 1] != byte) return null;
    const forward = runLength(true, data[probe..], data[probe..][0..1]);
    if (forward < min_run or data.len - probe - forward > probe) return null;
    var start: usize = probe;
    while (start > 0 and data[start - 1] == byte) : (start -= 1) {}
    return .{ .prefix = start + 1, .length = probe - start + forward - 1 };
}

const gc_min_general_compress_bytes = 16 * 1024;

fn compressGcObject(
    allocator: std.mem.Allocator,
    data: []const u8,
    output: *std.ArrayList(u8),
) !?[]const u8 {
    const min_uniform_bytes = 1024;
    if (data.len < min_uniform_bytes or data.len > objects.max_object_bytes) return null;
    if (data.len < gc_min_general_compress_bytes) {
        if (smallUniformRun(data)) |run| {
            return compressPeriodicRun(allocator, data, run.prefix, run.length, 1, output);
        }
        if (data.len >= 4 * 1024) {
            const probe = 256;
            for ([_]usize{ 2, 4, 8, 16, 32, 64 }) |distance| {
                if (data[probe] != data[probe + distance] or data[probe + 127] != data[probe + 127 + distance]) continue;
                if (periodicRun(data, distance, 8)) |run| {
                    if (try compressPeriodicRun(allocator, data, run.prefix, run.length, distance, output)) |encoded| return encoded;
                }
            }
        }
        return null;
    }
    const samples = sampleRepeats(data);
    if ((samples.short_mask & 1) != 0) {
        if (uniformRunPrefix(data)) |prefix| {
            return compressPeriodicRun(allocator, data, prefix, data.len - prefix, 1, output);
        }
    }
    const distances = samples.long[0..samples.long_count];
    if (samples.short_mask == 0 and distances.len == 0) return null;
    const period: ?usize = if (distances.len == 1 and samples.short_mask == 0)
        distances[0]
    else if (distances.len == 0 and @popCount(samples.short_mask) == 1)
        @as(usize, @ctz(samples.short_mask)) + 1
    else
        null;
    if (period) |distance| {
        if (periodicRun(data, distance, 32)) |run| {
            if (try compressPeriodicRun(allocator, data, run.prefix, run.length, distance, output)) |encoded| return encoded;
        }
    }
    // Wide distances can use up to 26 bits per match. Leave headroom for literals.
    const divisor: usize = if (samples.has_wide_distance) 64 else if (distances.len != 0) 96 else 128;
    const capacity = @max(gc_min_compressed_capacity, data.len / divisor + samples.seed_bytes);
    try output.ensureTotalCapacityPrecise(allocator, capacity);
    var writer = std.Io.Writer.fixed(output.allocatedSlice()[0..capacity]);
    encodeRepeatedRuns(data, samples.short_mask | standard_repeat_candidates, distances, &writer) catch return null;
    const encoded = writer.buffered();
    if (encoded.len >= data.len) return null;
    return encoded;
}

test "short uniform runs round trip every partial match length" {
    const allocator = std.testing.allocator;
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(allocator);
    var input: [2 * deflate_max_match + 4]u8 = undefined;
    var decoded: [input.len]u8 = @splat(0);
    for (0..deflate_max_match) |remainder| {
        const length = deflate_max_match + remainder;
        const sample = input[0 .. length + 4];
        @memset(sample[0 .. length + 1], 0xf3);
        sample[length + 1 ..][0..3].* = "end".*;
        const encoded = try compressPeriodicRun(allocator, sample, 1, length, 1, &output) orelse return error.ExpectedCompression;
        try std.testing.expectEqual(encoded.len, try zlib.inflateExact(encoded, decoded[0..sample.len]));
        try std.testing.expectEqualSlices(u8, sample, decoded[0..sample.len]);
    }
}

test "uniform GC encoding uses two bits per full match" {
    const allocator = std.testing.allocator;
    const input = try allocator.alloc(u8, 2 * 1024 * 1024 + 7);
    defer allocator.free(input);
    @memset(input, 0xf3);
    @memcpy(input[0..4], "seed");
    var compressed: std.ArrayList(u8) = .empty;
    defer compressed.deinit(allocator);
    const encoded = (try compressGcObject(allocator, input, &compressed)) orelse return error.ExpectedCompression;
    try std.testing.expect(encoded.len < input.len / 900);
    const decoded = try allocator.alloc(u8, input.len);
    defer allocator.free(decoded);
    try std.testing.expectEqual(encoded.len, try zlib.inflateExact(encoded, decoded));
    try std.testing.expectEqualSlices(u8, input, decoded);
}

test "batched repeat bits match scalar emission" {
    const offsets = [_]u15{ 0, 3, 255, 32767 };
    const counts = [_]usize{ 31, 32, 33, 127 };
    for (offsets) |offset| {
        const code = repeatCode(offset);
        for (0..8) |prefix_len| {
            const prefix: u5 = std.math.cast(u5, prefix_len) orelse return error.Overflow;
            for (counts) |count| {
                var scalar_bytes: [512]u8 = undefined;
                var batched_bytes: [512]u8 = undefined;
                var scalar_writer = std.Io.Writer.fixed(&scalar_bytes);
                var batched_writer = std.Io.Writer.fixed(&batched_bytes);
                var scalar: FixedBitWriter = .{ .writer = &scalar_writer };
                var batched: FixedBitWriter = .{ .writer = &batched_writer };
                const prefix_bits = (@as(u32, 1) << prefix) - 1;
                try scalar.write(prefix_bits, prefix);
                try batched.write(prefix_bits, prefix);
                for (0..count) |_| try scalar.write(code.bits, code.length);
                try batched.repeatMatches(code, count);
                try std.testing.expectEqualSlices(u8, scalar_writer.buffered(), batched_writer.buffered());
                try std.testing.expectEqual(scalar.pending, batched.pending);
                try std.testing.expectEqual(scalar.count, batched.count);
            }
        }
    }
}

test "fixed run encoding round-trips supported repeat distances" {
    const allocator = std.testing.allocator;
    const input = try allocator.alloc(u8, 10 * 1024 * 1024 + 7);
    defer allocator.free(input);
    const section_len = input.len / max_repeat_distance;
    for (0..max_repeat_distance) |section| {
        const start = section * section_len;
        const period = section + 1;
        for (input[start..][0..section_len], 0..) |*byte, index| {
            byte.* = std.math.cast(u8, 0xe0 + (index % period)) orelse return error.Overflow;
        }
    }
    @memset(input[section_len * max_repeat_distance ..], 0x80);
    for (input[0..64], 0..) |*byte, index| {
        byte.* = std.math.cast(u8, index) orelse return error.Overflow;
    }
    const compressed_buffer = try allocator.alloc(u8, gc_min_compressed_capacity * 2);
    defer allocator.free(compressed_buffer);
    var writer = std.Io.Writer.fixed(compressed_buffer);
    try encodeRepeatedRuns(input, std.math.maxInt(u32), &.{}, &writer);
    const compressed = writer.buffered();
    const decoded = try allocator.alloc(u8, input.len);
    defer allocator.free(decoded);
    try std.testing.expectEqual(compressed.len, try zlib.inflateExact(compressed, decoded));
    try std.testing.expectEqualSlices(u8, input, decoded);
}

test "GC samples and encodes a 256-byte period" {
    const allocator = std.testing.allocator;
    const input = try allocator.alloc(u8, 10 * 1024 * 1024 + 7);
    defer allocator.free(input);
    for (input, 0..) |*byte, index| byte.* = @truncate(index);
    var compressed: std.ArrayList(u8) = .empty;
    defer compressed.deinit(allocator);
    const encoded = (try compressGcObject(allocator, input, &compressed)) orelse return error.ExpectedCompression;
    const decoded = try allocator.alloc(u8, input.len);
    defer allocator.free(decoded);
    try std.testing.expectEqual(encoded.len, try zlib.inflateExact(encoded, decoded));
    try std.testing.expectEqualSlices(u8, input, decoded);
}

test "GC encodes repeats at the DEFLATE window boundary" {
    const allocator = std.testing.allocator;
    const input = try allocator.alloc(u8, 5 * 1024 * 1024 + 11);
    defer allocator.free(input);
    var prng = std.Random.DefaultPrng.init(17);
    prng.random().bytes(input[0..deflate_max_distance]);
    var written: usize = deflate_max_distance;
    while (written < input.len) {
        const next = @min(written, input.len - written);
        @memcpy(input[written..][0..next], input[0..next]);
        written += next;
    }
    const samples = sampleRepeats(input);
    try std.testing.expectEqualSlices(usize, &.{deflate_max_distance}, samples.long[0..samples.long_count]);
    var compressed: std.ArrayList(u8) = .empty;
    defer compressed.deinit(allocator);
    const encoded = (try compressGcObject(allocator, input, &compressed)) orelse return error.ExpectedCompression;
    // The dynamic block follows the stored seed and its framing.
    try std.testing.expectEqual(@as(u8, 0b100), encoded[7 + deflate_max_distance] & 7);
    const decoded = try allocator.alloc(u8, input.len);
    defer allocator.free(decoded);
    try std.testing.expectEqual(encoded.len, try zlib.inflateExact(encoded, decoded));
    try std.testing.expectEqualSlices(u8, input, decoded);
}

const pack_crc_tables = blk: {
    @setEvalBranchQuota(20_000);
    var tables: [16][256]u32 = @splat(@splat(0));
    for (&tables[0], 0..) |*slot, i| {
        var value: u32 = i;
        for (0..8) |_| value = (value >> 1) ^ ((value & 1) * 0xedb88320);
        slot.* = value;
    }
    for (tables[0], 0..) |initial, i| {
        var value = initial;
        for (1..tables.len) |lane| {
            const low: u8 = @truncate(value);
            value = (value >> 8) ^ tables[0][low];
            tables[lane][i] = value;
        }
    }
    break :blk tables;
};

const pack_crc_clmul_compiled = builtin.cpu.arch == .x86_64 and builtin.zig_backend == .stage2_llvm;
const PackCrcBackend = enum(u8) { unknown, portable, clmul };
var pack_crc_backend = std.atomic.Value(PackCrcBackend).init(.unknown);

fn packCrcClmulAvailable() bool {
    if (comptime !pack_crc_clmul_compiled) return false;
    const cached = pack_crc_backend.load(.seq_cst);
    if (cached != .unknown) return cached == .clmul;
    var ecx: u32 = undefined;
    asm volatile ("cpuid"
        : [features] "={ecx}" (ecx),
        : [leaf] "{eax}" (@as(u32, 1)),
        : .{ .rax = true, .rbx = true, .rdx = true });
    const supported = (ecx & (1 << 1)) != 0;
    pack_crc_backend.store(if (supported) .clmul else .portable, .seq_cst);
    return supported;
}

const CrcLanes = @Vector(2, u64);

inline fn packCrcMultiply(a: CrcLanes, b: CrcLanes, comptime lanes: u8) CrcLanes {
    return asm ("pclmulqdq %[lanes], %[b], %[out]"
        : [out] "=x" (-> CrcLanes),
        : [a] "0" (a),
          [b] "x" (b),
          [lanes] "i" (lanes),
    );
}

// Fold complete 16-byte blocks in reflected IEEE CRC-32 order. Constants
// follow the 128-bit folding and Barrett reduction used in Go's hash/crc32.
fn packCrcClmul(bytes: []const u8) u32 {
    const fold: CrcLanes = .{ 0x1751997d0, 0x0ccaa009e };
    var state: CrcLanes = @as(CrcLanes, @bitCast(bytes[0..16].*)) ^ CrcLanes{ 0xffffffff, 0 };
    var cursor: usize = 16;
    const min_parallel_fold_bytes = 32 * 1024;
    if (bytes.len >= min_parallel_fold_bytes) {
        const fold_four: CrcLanes = .{ 0x154442bd4, 0x1c6e41596 };
        var streams: [4]CrcLanes = .{
            state,
            @bitCast(bytes[16..32].*),
            @bitCast(bytes[32..48].*),
            @bitCast(bytes[48..64].*),
        };
        cursor = 64;
        while (bytes.len - cursor >= 64) : (cursor += 64) {
            const block = bytes[cursor..][0..64];
            inline for (0..4) |lane| {
                streams[lane] = packCrcMultiply(streams[lane], fold_four, 0) ^
                    packCrcMultiply(streams[lane], fold_four, 0x11) ^
                    @as(CrcLanes, @bitCast(block[lane * 16 ..][0..16].*));
            }
        }
        state = streams[0];
        for (streams[1..]) |stream| {
            state = packCrcMultiply(state, fold, 0) ^ packCrcMultiply(state, fold, 0x11) ^ stream;
        }
    }
    while (bytes.len - cursor >= 16) : (cursor += 16) {
        state = packCrcMultiply(state, fold, 0) ^ packCrcMultiply(state, fold, 0x11) ^
            @as(CrcLanes, @bitCast(bytes[cursor..][0..16].*));
    }
    state = CrcLanes{ state[1], 0 } ^ packCrcMultiply(fold, state, 1);
    const low32: CrcLanes = .{ 0xffffffff, 0 };
    const shifted: CrcLanes = .{ (state[0] >> 32) | (state[1] << 32), state[1] >> 32 };
    state = shifted ^ packCrcMultiply(state & low32, .{ 0x163cd6124, 0 }, 0);
    const polynomial: CrcLanes = .{ 0x1db710641, 0x1f7011641 };
    const quotient = packCrcMultiply(state & low32, polynomial, 0x10) & low32;
    const residue = state ^ packCrcMultiply(quotient, polynomial, 0);
    return @truncate(residue[0] >> 32);
}

fn packEntryCrc(bytes: []const u8) u32 {
    var crc: u32 = 0xffffffff;
    var cursor: usize = 0;
    if (pack_crc_clmul_compiled and bytes.len >= 64 and packCrcClmulAvailable()) {
        cursor = bytes.len & ~@as(usize, 15);
        crc = packCrcClmul(bytes[0..cursor]);
    }
    while (bytes.len - cursor >= 16) : (cursor += 16) {
        const chunk = bytes[cursor..][0..16];
        const first = std.mem.readInt(u32, chunk[0..4], .little) ^ crc;
        crc = 0;
        inline for (0..4) |index| {
            const byte: u8 = @truncate(first >> (index * 8));
            crc ^= pack_crc_tables[15 - index][byte];
        }
        inline for (4..16) |index| crc ^= pack_crc_tables[15 - index][chunk[index]];
    }
    while (bytes.len - cursor >= 8) : (cursor += 8) {
        const chunk = bytes[cursor..][0..8];
        const first = std.mem.readInt(u32, chunk[0..4], .little) ^ crc;
        const b0: u8 = @truncate(first);
        const b1: u8 = @truncate(first >> 8);
        const b2: u8 = @truncate(first >> 16);
        const b3: u8 = @truncate(first >> 24);
        crc = pack_crc_tables[7][b0] ^ pack_crc_tables[6][b1] ^
            pack_crc_tables[5][b2] ^ pack_crc_tables[4][b3] ^
            pack_crc_tables[3][chunk[4]] ^ pack_crc_tables[2][chunk[5]] ^
            pack_crc_tables[1][chunk[6]] ^ pack_crc_tables[0][chunk[7]];
    }
    for (bytes[cursor..]) |byte| {
        const low: u8 = @truncate(crc ^ byte);
        crc = (crc >> 8) ^ pack_crc_tables[0][low];
    }
    return ~crc;
}

test "sliced pack CRC agrees with the standard CRC across block boundaries" {
    const large = 32 * 1024;
    var bytes: [large + 64]u8 = undefined;
    var random = std.Random.DefaultPrng.init(11);
    random.random().bytes(&bytes);
    for (0..1026) |len| {
        try std.testing.expectEqual(std.hash.Crc32.hash(bytes[0..len]), packEntryCrc(bytes[0..len]));
    }
    for (large - 1..bytes.len + 1) |len| {
        try std.testing.expectEqual(std.hash.Crc32.hash(bytes[0..len]), packEntryCrc(bytes[0..len]));
    }
}

const max_gc_batch: usize = 131072;
const max_gc_inflated_bytes: usize = 128 * 1024 * 1024;

const invalid_loose_nibble: u8 = 0xff;
const loose_nibbles = blk: {
    var table: [256]u8 = @splat(invalid_loose_nibble);
    for ("0123456789abcdef", 0..) |byte, value| table[byte] = std.math.cast(u8, value) orelse @compileError("nibble out of range");
    break :blk table;
};

fn decodeLooseHexBlock(input: *const [16]u8, output: *[8]u8) bool {
    const Vector = @Vector(16, u8);
    const bytes: Vector = input.*;
    const digits = bytes -% @as(Vector, @splat('0'));
    const letters = bytes -% @as(Vector, @splat('a'));
    const digit_valid = digits <= @as(Vector, @splat(9));
    const valid = @select(bool, digit_valid, @as(@Vector(16, bool), @splat(true)), letters <= @as(Vector, @splat(5)));
    if (!@reduce(.And, valid)) return false;
    const nibbles = @select(u8, digit_valid, digits, letters +% @as(Vector, @splat(10)));
    const high = @shuffle(u8, nibbles, undefined, @as(@Vector(8, i32), .{ 0, 2, 4, 6, 8, 10, 12, 14 }));
    const low = @shuffle(u8, nibbles, undefined, @as(@Vector(8, i32), .{ 1, 3, 5, 7, 9, 11, 13, 15 }));
    output.* = (high << @as(@Vector(8, u3), @splat(4))) | low;
    return true;
}

fn decodeLooseName(oid: *objects.Oid, name: *const [38]u8) bool {
    if (!decodeLooseHexBlock(name[0..16], oid[1..9])) return false;
    if (!decodeLooseHexBlock(name[16..32], oid[9..17])) return false;
    for (oid[17..], 0..) |*byte, index| {
        const pair = name[32 + index * 2 ..][0..2];
        const high = loose_nibbles[pair[0]];
        const low = loose_nibbles[pair[1]];
        if ((high | low) == invalid_loose_nibble) return false;
        byte.* = (high << 4) | low;
    }
    return true;
}

test "GC loose name decoder accepts lowercase only in every position" {
    const name = "0123456789abcdef0123456789abcdef012345";
    var oid: objects.Oid = @splat(0);
    try std.testing.expect(decodeLooseName(&oid, name));
    try std.testing.expectEqualStrings("00" ++ name, &objects.formatOid(oid));
    for (0..name.len) |pos| {
        var candidate = name.*;
        for (0..256) |value| {
            const byte: u8 = @truncate(value);
            candidate[pos] = byte;
            const valid = (byte >= '0' and byte <= '9') or (byte >= 'a' and byte <= 'f');
            try std.testing.expectEqual(valid, decodeLooseName(&oid, &candidate));
        }
    }
}

const GcScan = struct {
    visits: usize = 0,
    count: usize = 0,
    oids: std.ArrayList(objects.Oid) = .empty,

    fn read(self: *GcScan, allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, shards: []const [2]u8, threshold: usize) !void {
        var buffer: [16384]u8 align(@alignOf(usize)) = undefined;
        var entries: [64]std.Io.Dir.Entry = undefined;
        for (shards) |shard| {
            const shard_byte = (loose_nibbles[shard[0]] << 4) | loose_nibbles[shard[1]];
            const child = dir.openDir(io, &shard, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound, error.NotDir, error.SymLinkLoop => continue,
                else => return err,
            };
            defer child.close(io);
            var reader = std.Io.Dir.Reader.init(child, &buffer);
            reader.state = .reading;
            while (reader.state != .finished) {
                const n = try reader.read(io, &entries);
                for (entries[0..n]) |entry| {
                    if (self.visits >= pack.max_pack_objects) return error.TooManyObjects;
                    self.visits += 1;
                    if (entry.kind != .file or entry.name.len != 38) continue;
                    var oid: objects.Oid = undefined;
                    oid[0] = shard_byte;
                    if (!decodeLooseName(&oid, entry.name[0..38])) continue;
                    self.count += 1;
                    if (self.oids.items.len < max_gc_batch) try self.oids.append(allocator, oid);
                    if (self.count > threshold and self.oids.items.len == max_gc_batch) return;
                }
            }
        }
    }
};

// A failed speculative range is retried in order, since it may extend
// beyond the point where the serial scan would have stopped.
fn scanGcRange(scan: *GcScan, worker: GcWorkerOptions, dir: std.Io.Dir, names: []const [2]u8, threshold: usize) bool {
    scan.read(worker.allocator, worker.io, dir, names, threshold) catch return false;
    return true;
}

fn scanGcParallel(repo: Repo, dir: std.Io.Dir, threshold: usize, scan: *GcScan, worker: GcWorkerOptions, names: []const [2]u8) !bool {
    const limit = 7;
    const readers: usize = if (threshold >= 2 * max_gc_batch and scan.count >= 6144 and worker.spare_cpus >= limit)
        8
    else if (scan.count >= 512 and worker.spare_cpus >= 3)
        4
    else
        2;
    const chunk = names.len / readers;
    var tails: [limit]GcScan = @splat(.{});
    defer for (&tails) |*tail| tail.oids.deinit(worker.allocator);
    var tasks: [limit]std.Io.Future(bool) = @splat(.{ .any_future = null, .result = false });
    // Start at the end so the main reader can cover any unassigned ranges.
    var end = names.len;
    var started: usize = 0;
    for (0..readers - 1) |i| {
        const start = end - chunk;
        tasks[i] = worker.io.concurrent(scanGcRange, .{ &tails[i], worker, dir, names[start..end], threshold }) catch |err| switch (err) {
            error.ConcurrencyUnavailable => break,
        };
        started += 1;
        end = start;
    }
    const front = scan.read(repo.allocator, repo.io, dir, names[0..end], threshold);
    var complete = true;
    for (tasks[0..started]) |*task| {
        if (!task.await(worker.io)) complete = false;
    }
    try front;
    if (scan.count > threshold and scan.oids.items.len == max_gc_batch) return true;
    var visits = scan.visits;
    var total = scan.count;
    for (tails[0..started]) |tail| {
        visits += tail.visits;
        total += tail.count;
    }
    if (!complete or visits > pack.max_pack_objects) {
        try scan.read(repo.allocator, repo.io, dir, names[end..], threshold);
        return scan.count > threshold;
    }
    if (total <= threshold) return false;
    try scan.oids.ensureTotalCapacityPrecise(repo.allocator, @min(total, max_gc_batch));
    for (0..started) |i| {
        const tail = tails[started - 1 - i].oids.items;
        const take = @min(tail.len, max_gc_batch - scan.oids.items.len);
        try scan.oids.appendSlice(repo.allocator, tail[0..take]);
    }
    return true;
}

const gc_lock_name = "ugit-gc.lock";

fn collectLooseGcObjects(repo: Repo, dir: std.Io.Dir, threshold: usize, scan: *GcScan, options: ?GcWorkerOptions) !bool {
    var names: [256][2]u8 = @splat(@splat(0));
    var len: usize = 0;
    var shards = dir.iterateAssumeFirstIteration();
    while (try shards.next(repo.io)) |shard| {
        if (scan.visits >= pack.max_pack_objects) return error.TooManyObjects;
        scan.visits += 1;
        // A concurrent collector already owns this store. Skip the shard
        // scan, but still require exclusive creation after a lock-free scan.
        if (std.mem.eql(u8, shard.name, gc_lock_name)) return false;
        if (shard.kind != .directory or shard.name.len != 2) continue;
        const high = loose_nibbles[shard.name[0]];
        const low = loose_nibbles[shard.name[1]];
        if ((high | low) == invalid_loose_nibble) continue;
        if (len == names.len) return error.TooManyObjects;
        names[len] = shard.name[0..2].*;
        len += 1;
    }
    const sample = 8;
    const start = @min(sample, len);
    try scan.read(repo.allocator, repo.io, dir, names[0..start], threshold);
    if (scan.count > threshold and scan.oids.items.len == max_gc_batch) return true;
    if (options) |worker| {
        if (len >= 128 and scan.count >= 128 and worker.spare_cpus != 0) {
            return scanGcParallel(repo, dir, threshold, scan, worker, names[start..len]);
        }
    }
    try scan.read(repo.allocator, repo.io, dir, names[start..len], threshold);
    return scan.count > threshold;
}

fn removePackedLoose(io: std.Io, dir: std.Io.Dir, oids: []const objects.Oid) !void {
    var cursor: usize = 0;
    while (cursor < oids.len) {
        const first = oids[cursor];
        const hex = objects.formatOid(first);
        const start = cursor;
        while (cursor < oids.len and oids[cursor][0] == first[0]) cursor += 1;
        const child = dir.openDir(io, hex[0..2], .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer child.close(io);
        for (oids[start..cursor]) |oid| {
            const name = objects.formatOid(oid);
            child.deleteFile(io, name[2..]) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            };
        }
    }
}

// Keep all unlinks from the same shard on one thread.
fn gcShardSplit(oids: []const objects.Oid, target: usize) usize {
    if (target >= oids.len) return oids.len;
    const shard = oids[target][0];
    var before = target;
    while (before > 0 and oids[before - 1][0] == shard) : (before -= 1) {}
    var after = target;
    while (after < oids.len and oids[after][0] == shard) : (after += 1) {}
    return if (before != 0 and (after == oids.len or target - before < after - target)) before else after;
}

fn removeGcLoose(io: std.Io, background: ?std.Io, dir: std.Io.Dir, oids: []const objects.Oid, spare: usize) !void {
    const worker_io = background orelse return removePackedLoose(io, dir, oids);
    if (oids.len < 256 or spare == 0) return removePackedLoose(io, dir, oids);
    const workers: usize = if (spare >= 2 and oids.len >= 1024) 2 else 1;
    const Result = @typeInfo(@TypeOf(removePackedLoose)).@"fn".return_type.?;
    var tasks: [2]std.Io.Future(Result) = @splat(.{ .any_future = null, .result = {} });
    var started: usize = 0;
    var remaining = oids;
    for (0..workers) |i| {
        const split = gcShardSplit(remaining, remaining.len / (workers + 1 - i));
        if (split == remaining.len) break;
        tasks[i] = worker_io.concurrent(removePackedLoose, .{ worker_io, dir, remaining[0..split] }) catch |err| switch (err) {
            error.ConcurrencyUnavailable => break,
        };
        started += 1;
        remaining = remaining[split..];
    }
    var result = removePackedLoose(io, dir, remaining);
    for (tasks[0..started]) |*task| {
        task.await(worker_io) catch |err| {
            result = err;
        };
    }
    return result;
}

fn checkGcPackCapacity(io: std.Io, dir: std.Io.Dir) !void {
    const packs = dir.openDir(io, "pack", .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer packs.close(io);
    var iterator = packs.iterateAssumeFirstIteration();
    // Leave room for both the new pack and its index.
    for (0..pack.max_packs - 1) |_| {
        if (try iterator.next(io) == null) return;
    }
    return error.TooManyPacks;
}

const gc_stored_block_bytes: usize = 65535;
const gc_delta_capacity: usize = 1024 * 1024;

const GcDeltaBase = struct {
    entry_offset: usize,
    payload_offset: usize,
    kind: objects.Kind,
    size: usize,
};

const gc_min_delta_bytes: usize = 4 * 1024;
const gc_max_delta_bytes: usize = @min(objects.max_object_bytes, pack.max_pack_bytes - gc_delta_capacity);

const GcDelta = struct {
    base_offset: usize,
    instructions: []const u8,
};

// Retain a second candidate when interleaved revisions share an edge
// or map to the same slot. Check the full key before probing the pack.
const GcEdgeTable = struct {
    const Entry = struct { key: u64, base: GcDeltaBase };
    const Bucket = [2]?Entry;
    slots: [256]Bucket = @splat(@splat(null)),

    fn remember(self: *GcEdgeTable, key: u64, base: GcDeltaBase) void {
        const slot = &self.slots[@intCast(key & 0xff)];
        slot[1] = slot[0];
        slot[0] = .{ .key = key, .base = base };
    }

    fn find(self: *const GcEdgeTable, key: u64, index: usize) ?GcDeltaBase {
        const entry = self.slots[@intCast(key & 0xff)][index] orelse return null;
        return if (entry.key == key) entry.base else null;
    }
};

test "GC edge buckets distinguish colliding keys and evict the oldest base" {
    var table: GcEdgeTable = .{};
    for ([_]u64{ 1, 257, 513 }, 0..) |key, i| {
        table.remember(key, .{
            .entry_offset = i,
            .payload_offset = i,
            .kind = .blob,
            .size = 8192,
        });
    }
    try std.testing.expect(table.find(1, 0) == null);
    try std.testing.expect(table.find(1, 1) == null);
    try std.testing.expect(table.find(257, 0) == null);
    const older = table.find(257, 1) orelse return error.MissingBase;
    try std.testing.expectEqual(1, older.entry_offset);
    const newer = table.find(513, 0) orelse return error.MissingBase;
    try std.testing.expectEqual(2, newer.entry_offset);
}

const GcDeltaBases = struct {
    const capacity: usize = 8;
    const min_short_bytes: usize = 512;

    short: GcEdgeTable = .{},
    bases: [capacity]?GcDeltaBase = @splat(null),
    similar: [256]?GcDeltaBase = @splat(null),
    by_prefix: GcEdgeTable = .{},
    by_suffix: GcEdgeTable = .{},
    next: usize = 0,

    fn remember(self: *GcDeltaBases, base: GcDeltaBase, data: []const u8) void {
        if (base.size < min_short_bytes or base.size > gc_max_delta_bytes) return;
        if (base.size < gc_min_delta_bytes) {
            self.short.remember(shortKey(data), base);
            return;
        }
        self.bases[self.next] = base;
        self.similar[similarSlot(data)] = base;
        self.by_prefix.remember(prefixKey(data), base);
        self.by_suffix.remember(suffixKey(data), base);
        self.next = (self.next + 1) % capacity;
    }

    // Keep small files out of the recent large-base ring. Sample away
    // from the header and the midpoint, where revisions often differ.
    fn shortKey(data: []const u8) u64 {
        const probe = data[data.len / 4 ..][0..32];
        return std.hash.Wyhash.hash(data.len, probe);
    }

    fn similarSlot(data: []const u8) u8 {
        const middle = data.len / 2;
        const probe = data[middle..][0..32];
        return @truncate(std.hash.Wyhash.hash(data.len, probe));
    }

    fn prefixKey(data: []const u8) u64 {
        return std.hash.Wyhash.hash(0, data[256..320]);
    }

    fn suffixKey(data: []const u8) u64 {
        return std.hash.Wyhash.hash(0, data[data.len - 320 .. data.len - 256]);
    }

    /// Borrows instructions from scratch until the next write to scratch.
    fn match(
        self: *const GcDeltaBases,
        allocator: std.mem.Allocator,
        packed_bytes: []const u8,
        object: Repo.Object,
        scratch: *std.ArrayList(u8),
    ) !?GcDelta {
        if (object.data.len < min_short_bytes or object.data.len > gc_max_delta_bytes) return null;
        if (object.data.len < gc_min_delta_bytes) {
            const key = shortKey(object.data);
            const base = self.short.find(key, 0) orelse self.short.find(key, 1) orelse return null;
            if (base.kind != object.kind or base.size != object.data.len or base.payload_offset > packed_bytes.len) return null;
            const stored = packed_bytes[base.payload_offset..];
            if (!gcDeltaProbe(stored, base.size, object.data, .{})) return null;
            const budget = base.size / 8;
            try scratch.ensureTotalCapacityPrecise(allocator, budget);
            var writer = std.Io.Writer.fixed(scratch.allocatedSlice()[0..budget]);
            encodeStoredBaseDelta(&writer, stored, base.size, object.data, .{}) catch return null;
            return .{ .base_offset = base.entry_offset, .instructions = writer.buffered() };
        }
        // Stored bases enter the ring in increasing pack offset order.
        var oldest_recent = packed_bytes.len;
        for (0..capacity) |i| {
            const index = (self.next + capacity - 1 - i) % capacity;
            const base = self.bases[index] orelse break;
            oldest_recent = base.entry_offset;
            if (try buildGcStoredBaseDelta(allocator, base, packed_bytes, object, scratch, .aligned)) |instructions| {
                return .{ .base_offset = base.entry_offset, .instructions = instructions };
            }
        }
        {
            var older_probe: ?usize = null;
            if (self.similar[similarSlot(object.data)]) |base| {
                if (base.size == object.data.len and base.entry_offset < oldest_recent) {
                    older_probe = base.entry_offset;
                    if (try buildGcStoredBaseDelta(allocator, base, packed_bytes, object, scratch, .aligned)) |instructions| {
                        return .{ .base_offset = base.entry_offset, .instructions = instructions };
                    }
                }
            }
            const head = prefixKey(object.data);
            const tail = suffixKey(object.data);
            var tried: [4]usize = @splat(0);
            var count: usize = 0;
            for (0..2) |index| {
                const prefix = self.by_prefix.find(head, index);
                const suffix = self.by_suffix.find(tail, index);
                for ([_]?GcDeltaBase{ prefix, suffix }) |candidate| {
                    const base = candidate orelse continue;
                    if (std.mem.findScalar(usize, tried[0..count], base.entry_offset) != null) continue;
                    tried[count] = base.entry_offset;
                    count += 1;
                    const search: GcDeltaSearch = if (base.entry_offset >= oldest_recent or older_probe == base.entry_offset)
                        .shifted_only
                    else
                        .edge;
                    if (try buildGcStoredBaseDelta(allocator, base, packed_bytes, object, scratch, search)) |instructions| {
                        return .{ .base_offset = base.entry_offset, .instructions = instructions };
                    }
                }
            }
            // Prefer a compact delta from any candidate before spending up
            // to a third of the object on a larger aligned replacement.
            const base = self.by_prefix.find(head, 0) orelse return null;
            const suffix = self.by_suffix.find(tail, 0) orelse return null;
            if (base.entry_offset != suffix.entry_offset or base.kind != object.kind or
                base.size != object.data.len or base.payload_offset > packed_bytes.len or
                base.size / 8 >= gc_delta_capacity) return null;
            const budget = @min(gc_delta_capacity, base.size / 3);
            try scratch.ensureTotalCapacityPrecise(allocator, budget);
            var writer = std.Io.Writer.fixed(scratch.allocatedSlice()[0..budget]);
            const stored = packed_bytes[base.payload_offset..];
            encodeStoredBaseDelta(&writer, stored, base.size, object.data, .{}) catch return null;
            return .{ .base_offset = base.entry_offset, .instructions = writer.buffered() };
        }
    }
};

fn writeGcDeltaSize(writer: *std.Io.Writer, size: usize) !void {
    var remaining = size;
    while (remaining >= 128) : (remaining >>= 7) {
        try writer.writeByte(0x80 | @as(u8, @as(u7, @truncate(remaining))));
    }
    try writer.writeByte(@truncate(remaining));
}

fn writeGcDeltaCopy(writer: *std.Io.Writer, offset: usize, size: usize) !void {
    const start = std.math.cast(u32, offset) orelse return error.Overflow;
    const count = std.math.cast(u24, size) orelse return error.Overflow;
    var fields: [7]u8 = undefined;
    std.mem.writeInt(u32, fields[0..4], start, .little);
    // An omitted length represents a 64 KiB copy.
    std.mem.writeInt(u24, fields[4..7], if (count == 65536) 0 else count, .little);
    var instruction: [8]u8 = @splat(0);
    instruction[0] = 0x80;
    var end: usize = 1;
    for (fields, 0..) |byte, index| {
        if (byte == 0) continue;
        instruction[0] |= @as(u8, 1) << @as(u3, @intCast(index));
        instruction[end] = byte;
        end += 1;
    }
    try writer.writeAll(instruction[0..end]);
}

fn writeGcDeltaLiterals(writer: *std.Io.Writer, data: []const u8) !void {
    var cursor: usize = 0;
    while (cursor < data.len) {
        const count = @min(data.len - cursor, 127);
        try writer.writeByte(@truncate(count));
        try writer.writeAll(data[cursor..][0..count]);
        cursor += count;
    }
}

const GcDeltaWriter = struct {
    writer: *std.Io.Writer,
    copy_start: usize = 0,
    copy_len: usize = 0,

    fn flushCopy(self: *GcDeltaWriter) !void {
        try writeGcDeltaRun(self.writer, self.copy_start, self.copy_len);
        self.copy_len = 0;
    }

    fn copy(self: *GcDeltaWriter, start: usize, length: usize) !void {
        if (self.copy_len != 0 and self.copy_start + self.copy_len == start) {
            self.copy_len += length;
            return;
        }
        try self.flushCopy();
        self.copy_start = start;
        self.copy_len = length;
    }

    fn literals(self: *GcDeltaWriter, data: []const u8) !void {
        if (data.len == 0) return;
        try self.flushCopy();
        try writeGcDeltaLiterals(self.writer, data);
    }
};

fn writeGcDeltaChangedChunk(
    writer: *GcDeltaWriter,
    offset: usize,
    base: []const u8,
    target: []const u8,
) !void {
    const copy_instruction_bytes = 8;
    const prefix = runLength(false, target, base);
    var suffix: usize = 0;
    while (suffix < target.len - prefix) : (suffix += 1) {
        const last = target.len - 1 - suffix;
        if (target[last] != base[last]) break;
    }
    const prefix_copy = if (prefix >= copy_instruction_bytes) prefix else 0;
    const suffix_copy = if (suffix >= copy_instruction_bytes) suffix else 0;
    if (prefix_copy != 0) try writer.copy(offset, prefix_copy);
    const literal_end = target.len - suffix_copy;
    try writer.literals(target[prefix_copy..literal_end]);
    if (suffix_copy != 0) try writer.copy(offset + literal_end, suffix_copy);
}

const GcDeltaAlignment = struct {
    base_start: usize = 0,
    target_start: usize = 0,
};

fn storedPayloadIndex(offset: usize) usize {
    // Two zlib header bytes and five bytes per stored block, including the current block.
    return 7 + offset + (offset / gc_stored_block_bytes) * 5;
}

fn encodeStoredBaseDelta(
    writer: *std.Io.Writer,
    stored: []const u8,
    base_size: usize,
    data: []const u8,
    alignment: GcDeltaAlignment,
) !void {
    try writeGcDeltaSize(writer, base_size);
    try writeGcDeltaSize(writer, data.len);
    var delta_writer: GcDeltaWriter = .{ .writer = writer };
    try delta_writer.literals(data[0..alignment.target_start]);

    var base_cursor = alignment.base_start;
    var cursor = alignment.target_start;
    while (cursor < data.len and base_cursor < base_size) {
        const block_remaining = gc_stored_block_bytes - base_cursor % gc_stored_block_bytes;
        const len: usize = @min(block_remaining, base_size - base_cursor, data.len - cursor);
        const stored_pos = storedPayloadIndex(base_cursor);
        if (stored_pos > stored.len or len > stored.len - stored_pos) return error.InvalidPack;
        const base_block = stored[stored_pos..][0..len];
        const block = data[cursor..][0..len];
        if (std.mem.eql(u8, base_block, block)) {
            try delta_writer.copy(base_cursor, len);
        } else {
            var pos: usize = 0;
            while (pos < len) {
                const span = @min(len - pos, 1024);
                const chunk = block[pos..][0..span];
                const base_chunk = base_block[pos..][0..span];
                if (std.mem.eql(u8, base_chunk, chunk)) {
                    try delta_writer.copy(base_cursor + pos, span);
                } else {
                    try writeGcDeltaChangedChunk(&delta_writer, base_cursor + pos, base_chunk, chunk);
                }
                pos += span;
            }
        }
        cursor += len;
        base_cursor += len;
    }
    try delta_writer.literals(data[cursor..]);
    try delta_writer.flushCopy();
}

fn gcDeltaProbe(
    stored: []const u8,
    base_size: usize,
    data: []const u8,
    alignment: GcDeltaAlignment,
) bool {
    const probe_len = 64;
    const overlap = @min(base_size - alignment.base_start, data.len - alignment.target_start);
    const quarter = overlap / 4;
    const positions = [3]usize{ overlap / 2, quarter, overlap - quarter };
    const probe_count: usize = if (overlap >= 128 * 1024) 3 else 2;
    for (positions[0..probe_count]) |position| {
        var relative = position;
        const block_remaining = gc_stored_block_bytes - (alignment.base_start + relative) % gc_stored_block_bytes;
        if (block_remaining < probe_len) relative += block_remaining;
        if (relative > overlap or overlap - relative < probe_len) continue;
        const stored_pos = storedPayloadIndex(alignment.base_start + relative);
        if (stored_pos > stored.len or stored.len - stored_pos < probe_len) continue;
        if (std.mem.eql(u8, stored[stored_pos..][0..probe_len], data[alignment.target_start + relative ..][0..probe_len])) return true;
    }
    return false;
}

fn storedSharedEdge(
    comptime from_end: bool,
    stored: []const u8,
    base_size: usize,
    data: []const u8,
    limit: usize,
) !usize {
    var shared: usize = 0;
    while (shared < limit) {
        const base_edge = if (from_end) base_size - shared - 1 else shared;
        const in_block = base_edge % gc_stored_block_bytes;
        const block_remaining = if (from_end) in_block + 1 else gc_stored_block_bytes - in_block;
        const span = @min(limit - shared, block_remaining);
        const base_start = if (from_end) base_edge - (span - 1) else base_edge;
        const data_start = if (from_end) data.len - shared - span else shared;
        const stored_pos = storedPayloadIndex(base_start);
        if (stored_pos > stored.len or span > stored.len - stored_pos) return error.InvalidPack;
        const base_chunk = stored[stored_pos..][0..span];
        const chunk = data[data_start..][0..span];
        if (!std.mem.eql(u8, base_chunk, chunk)) {
            var matched: usize = 0;
            while (matched < span) : (matched += 1) {
                const pos = if (from_end) span - 1 - matched else matched;
                if (base_chunk[pos] != chunk[pos]) break;
            }
            return shared + matched;
        }
        shared += span;
    }
    return shared;
}

fn writeGcDeltaRun(writer: *std.Io.Writer, start: usize, length: usize) !void {
    const max_copy = std.math.maxInt(u24);
    var copied: usize = 0;
    while (copied < length) {
        const count = @min(length - copied, max_copy);
        try writeGcDeltaCopy(writer, start + copied, count);
        copied += count;
    }
}

fn encodeGcInteriorDelta(writer: *std.Io.Writer, stored: []const u8, base_size: usize, data: []const u8) !void {
    const overlap = @min(base_size, data.len);
    const prefix = try storedSharedEdge(false, stored, base_size, data, overlap);
    const suffix = try storedSharedEdge(true, stored, base_size, data, overlap - prefix);
    const replacement = data[prefix .. data.len - suffix];
    if (replacement.len > gc_delta_capacity / 2) return error.UnprofitableDelta;
    try writeGcDeltaSize(writer, base_size);
    try writeGcDeltaSize(writer, data.len);
    try writeGcDeltaRun(writer, 0, prefix);
    try writeGcDeltaLiterals(writer, replacement);
    try writeGcDeltaRun(writer, base_size - suffix, suffix);
}

const GcAnchor = struct {
    slot: u12,
    tag: u16,

    fn fromBytes(bytes: *const [8]u8) GcAnchor {
        const key = std.mem.readInt(u64, bytes, .little);
        const hash = key *% 0x9e3779b97f4a7c15;
        // The high four bits of each entry reject most collisions before
        // fetching base bytes. Reserve zero for unused entries.
        const tag: u16 = @truncate((hash >> 36) & 0xf000);
        return .{ .slot = @truncate(hash >> 52), .tag = @max(tag, 0x1000) };
    }
};

// Recover alignment after multiple insertions or deletions. Hashes only
// nominate a base offset. Compare every byte before emitting a copy.
fn encodeShiftedGcDelta(writer: *std.Io.Writer, stored: []const u8, size: usize, data: []const u8) !void {
    const min_match = 32;
    if (size > gc_max_delta_bytes or data.len > gc_max_delta_bytes) return error.UnprofitableDelta;
    if (size < min_match or storedPayloadIndex(size - 1) >= stored.len) return error.InvalidPack;
    var offsets: [4096]u16 = @splat(0);
    // Keep the same index size as the base grows. Recover bytes between
    // anchors by extending matches back into pending literals.
    const stride = @max(min_match, (size + offsets.len - 1) / offsets.len);
    for (0..size / stride) |i| {
        const pos = i * stride;
        if (gc_stored_block_bytes - pos % gc_stored_block_bytes < min_match) continue;
        const start = storedPayloadIndex(pos);
        const anchor = GcAnchor.fromBytes(stored[start..][0..8]);
        const index = std.math.cast(u12, i) orelse return error.Overflow;
        offsets[anchor.slot] = anchor.tag | @as(u16, index);
    }
    try writeGcDeltaSize(writer, size);
    try writeGcDeltaSize(writer, data.len);
    var cursor: usize = 0;
    var literal: usize = 0;
    while (data.len - cursor >= min_match) {
        const anchor = GcAnchor.fromBytes(data[cursor..][0..8]);
        const hit = offsets[anchor.slot];
        if (hit & 0xf000 == anchor.tag) {
            const pos = @as(usize, hit & 0x0fff) * stride;
            const span = @min(size - pos, data.len - cursor, gc_stored_block_bytes - pos % gc_stored_block_bytes);
            const start = storedPayloadIndex(pos);
            const base = stored[start..][0..span];
            const target = data[cursor..][0..span];
            if (std.mem.eql(u8, base[0..min_match], target[0..min_match])) {
                // A Git copy can span stored DEFLATE blocks. Skip the framing
                // between blocks and keep comparing at the same alignment.
                var length = runLength(false, target, base);
                const remaining = @min(size - pos, data.len - cursor);
                while (length < remaining and (pos + length) % gc_stored_block_bytes == 0) {
                    const next = storedPayloadIndex(pos + length);
                    const chunk = @min(remaining - length, gc_stored_block_bytes);
                    const matched = runLength(false, data[cursor + length ..][0..chunk], stored[next..][0..chunk]);
                    length += matched;
                    if (matched < chunk) break;
                }
                const limit = @min(cursor - literal, pos % gc_stored_block_bytes);
                var back: usize = 0;
                while (back < limit and stored[start - back - 1] == data[cursor - back - 1]) back += 1;
                try writeGcDeltaLiterals(writer, data[literal .. cursor - back]);
                try writeGcDeltaRun(writer, pos - back, length + back);
                cursor += length;
                literal = cursor;
                continue;
            }
        }
        cursor += 1;
        if (cursor - literal > writer.buffer.len) return error.UnprofitableDelta;
    }
    try writeGcDeltaLiterals(writer, data[literal..]);
}

const GcDeltaSearch = enum { aligned, edge, shifted_only };

fn hasShiftedInterior(stored: []const u8, data: []const u8, overlap: usize) bool {
    // Either edge may have been displaced from the lookup table. Check for
    // shared interior text before indexing files with common headers or footers.
    const budget = @min(gc_delta_capacity, overlap / 8);
    const radius = @min(budget, 8192);
    for ([_]usize{ overlap / 2, overlap / 4 }) |position| {
        const anchor_len = 32;
        const pos = if (gc_stored_block_bytes - position % gc_stored_block_bytes < anchor_len)
            position - anchor_len
        else
            position;
        const offset = storedPayloadIndex(pos);
        if (offset + anchor_len > stored.len) return false;
        const window = data[pos - radius .. pos + radius + anchor_len];
        if (std.mem.find(u8, window, stored[offset..][0..anchor_len]) != null) return true;
    }
    return false;
}

/// Borrows delta storage from scratch until the next write to scratch.
fn buildGcStoredBaseDelta(
    allocator: std.mem.Allocator,
    base: GcDeltaBase,
    bytes: []const u8,
    obj: Repo.Object,
    scratch: *std.ArrayList(u8),
    search: GcDeltaSearch,
) !?[]const u8 {
    const overlap = @min(obj.data.len, base.size);
    const extent = @max(obj.data.len, base.size);
    const delta_budget = @min(gc_delta_capacity, overlap / 8);
    if (obj.kind != base.kind or overlap < gc_min_delta_bytes or extent > gc_max_delta_bytes or
        extent - overlap > delta_budget / 2) return null;
    if (base.payload_offset > bytes.len) return null;
    const stored = bytes[base.payload_offset..];
    var alignment: GcDeltaAlignment = .{};
    var aligned = gcDeltaProbe(stored, base.size, obj.data, alignment);
    if (!aligned and obj.data.len != base.size) {
        alignment = .{
            .base_start = base.size - overlap,
            .target_start = obj.data.len - overlap,
        };
        const start = storedPayloadIndex(0);
        aligned = gcDeltaProbe(stored, base.size, obj.data, alignment) or
            (stored.len >= start + 64 and std.mem.eql(u8, stored[start..][0..64], obj.data[0..64]));
    }
    // An aligned probe already tried both encoders. A failed alignment
    // probe still needs the shifted search when an edge matched.
    if (aligned and search == .shifted_only) return null;
    if (!aligned and (search == .aligned or !hasShiftedInterior(stored, obj.data, overlap))) return null;
    try scratch.ensureTotalCapacityPrecise(allocator, delta_budget);
    const buffer = scratch.allocatedSlice()[0..delta_budget];
    var writer = std.Io.Writer.fixed(buffer);
    if (aligned and base.size != obj.data.len) {
        if (encodeGcInteriorDelta(&writer, stored, base.size, obj.data)) |_| {
            return writer.buffered();
        } else |_| {
            writer = .fixed(buffer);
        }
    }
    if (aligned) {
        if (encodeStoredBaseDelta(&writer, stored, base.size, obj.data, alignment)) |_| {
            return writer.buffered();
        } else |_| {
            writer = .fixed(buffer);
        }
    }
    encodeShiftedGcDelta(&writer, stored, base.size, obj.data) catch return null;
    return writer.buffered();
}

fn writeGcOfsDelta(writer: *std.Io.Writer, distance: usize, delta: []const u8) !void {
    try writePackEntryHeader(writer, 6, delta.len);
    var encoded: [10]u8 = undefined;
    var pos = encoded.len - 1;
    var remaining = distance;
    encoded[pos] = @as(u7, @truncate(remaining));
    while (remaining >= 128) {
        if (pos == 0) return error.Overflow;
        pos -= 1;
        remaining = (remaining >> 7) - 1;
        encoded[pos] = 0x80 | @as(u8, @as(u7, @truncate(remaining)));
    }
    try writer.writeAll(encoded[pos..]);
    try writeZlibStored(writer, delta);
}

test "GC resynchronizes multiple edits across stored block boundaries" {
    const allocator = std.testing.allocator;
    inline for (.{ 1, 25, 48 }) |scale| {
        const original = try allocator.alloc(u8, 160 * 1024 * scale);
        defer allocator.free(original);
        var prng = std.Random.DefaultPrng.init(193);
        prng.random().bytes(original);
        var stored: std.Io.Writer.Allocating = .init(allocator);
        defer stored.deinit();
        try writeZlibStored(&stored.writer, original);
        const edited = try std.mem.concat(allocator, u8, &.{
            original[0 .. 50123 * scale],
            "inserted text",
            original[50123 * scale .. 87543 * scale],
            original[87567 * scale .. 135791 * scale],
            "second edit",
            original[135791 * scale ..],
        });
        defer allocator.free(edited);
        var scratch: std.ArrayList(u8) = .empty;
        defer scratch.deinit(allocator);
        const delta = (try buildGcStoredBaseDelta(
            allocator,
            .{ .entry_offset = 0, .payload_offset = 0, .kind = .blob, .size = original.len },
            stored.written(),
            .{ .kind = .blob, .data = edited },
            &scratch,
            .aligned,
        )) orelse return error.ExpectedDelta;
        try std.testing.expect(delta.len < 1024);
        const decoded = try objects.applyDelta(allocator, original, delta);
        defer allocator.free(decoded);
        try std.testing.expectEqualSlices(u8, edited, decoded);
    }
}

test "GC reconstructs a large interior replacement within the wider delta budget" {
    const allocator = std.testing.allocator;
    var original: [32768]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(481);
    prng.random().bytes(&original);
    var stored: std.Io.Writer.Allocating = .init(allocator);
    defer stored.deinit();
    try writeZlibStored(&stored.writer, &original);
    var bases: GcDeltaBases = .{};
    bases.remember(.{
        .entry_offset = 0,
        .payload_offset = 0,
        .kind = .blob,
        .size = original.len,
    }, &original);
    var edited = original;
    prng.random().bytes(edited[8192..16384]);
    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(allocator);
    const obj: Repo.Object = .{ .kind = .blob, .data = &edited };
    const delta = (try bases.match(allocator, stored.written(), obj, &scratch)) orelse return error.ExpectedDelta;
    try std.testing.expect(delta.instructions.len <= edited.len / 3);
    const decoded = try objects.applyDelta(allocator, &original, delta.instructions);
    defer allocator.free(decoded);
    try std.testing.expectEqualSlices(u8, &edited, decoded);
    prng.random().bytes(edited[8192..24576]);
    try std.testing.expect(try bases.match(allocator, stored.written(), obj, &scratch) == null);
}

test "GC short delta reconstructs edited blobs within the size bounds" {
    const allocator = std.testing.allocator;
    var original: [4096]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(221);
    prng.random().bytes(&original);
    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(allocator);
    for ([_]usize{ 511, 512, 2048, 4095 }) |size| {
        var stored: std.Io.Writer.Allocating = .init(allocator);
        defer stored.deinit();
        try writeZlibStored(&stored.writer, original[0..size]);
        var bases: GcDeltaBases = .{};
        bases.remember(.{
            .entry_offset = 0,
            .payload_offset = 0,
            .kind = .blob,
            .size = size,
        }, original[0..size]);
        var edited = original;
        edited[size / 2] ^= 1;
        const obj: Repo.Object = .{ .kind = .blob, .data = edited[0..size] };
        const result = try bases.match(allocator, stored.written(), obj, &scratch);
        if (size == 511) {
            try std.testing.expect(result == null);
            continue;
        }
        const delta = result orelse return error.ExpectedDelta;
        const decoded = try objects.applyDelta(allocator, original[0..size], delta.instructions);
        defer allocator.free(decoded);
        try std.testing.expectEqualSlices(u8, obj.data, decoded);
    }
}

test "GC finds older equal-size delta bases after middle edits" {
    const allocator = std.testing.allocator;
    var original: [8192]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(92);
    prng.random().bytes(&original);
    var stored: std.Io.Writer.Allocating = .init(allocator);
    defer stored.deinit();
    try writeZlibStored(&stored.writer, &original);
    var edited = original;
    edited[edited.len / 2] ^= 1;
    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(allocator);
    for ([_]bool{ true, false }) |use_prefix| {
        var bases: GcDeltaBases = .{};
        bases.remember(.{
            .entry_offset = 0,
            .payload_offset = 0,
            .kind = .blob,
            .size = original.len,
        }, &original);
        var recent_shift = original;
        @memcpy(recent_shift[1013..7000], original[1000..6987]);
        const recent = (try bases.match(allocator, stored.written(), .{ .kind = .blob, .data = &recent_shift }, &scratch)) orelse return error.ExpectedDelta;
        const reconstructed = try objects.applyDelta(allocator, &original, recent.instructions);
        defer allocator.free(reconstructed);
        try std.testing.expectEqualSlices(u8, &recent_shift, reconstructed);
        bases.bases = @splat(null);
        bases.similar = @splat(null);
        if (use_prefix) bases.by_suffix = .{} else bases.by_prefix = .{};
        var unrelated = original;
        prng.random().bytes(unrelated[512..7680]);
        var rejected: std.ArrayList(u8) = .empty;
        defer rejected.deinit(allocator);
        try std.testing.expect(try bases.match(allocator, stored.written(), .{ .kind = .blob, .data = &unrelated }, &rejected) == null);
        try std.testing.expectEqual(0, rejected.capacity);

        var shifted = original;
        @memcpy(shifted[1013..7000], original[1000..6987]);
        for ([_][]u8{ &edited, &shifted }) |data| {
            const delta = (try bases.match(allocator, stored.written(), .{ .kind = .blob, .data = data }, &scratch)) orelse return error.ExpectedDelta;
            const decoded = try objects.applyDelta(allocator, &original, delta.instructions);
            defer allocator.free(decoded);
            try std.testing.expectEqualSlices(u8, data, decoded);
        }
    }
}

test "GC delta reconstructs sparsely changed stored blocks" {
    var copy_buffer: [8]u8 = undefined;
    var copy_writer = std.Io.Writer.fixed(&copy_buffer);
    try writeGcDeltaCopy(&copy_writer, 0, 65536);
    try std.testing.expectEqualSlices(u8, &.{0x80}, copy_writer.buffered());

    const allocator = std.testing.allocator;
    const data = try allocator.alloc(u8, 12 * 1024 * 1024);
    defer allocator.free(data);
    var prng = std.Random.DefaultPrng.init(42);
    prng.random().bytes(data);
    var stored_writer: std.Io.Writer.Allocating = .init(allocator);
    defer stored_writer.deinit();
    try writeZlibStored(&stored_writer.writer, data);
    const original = try allocator.dupe(u8, data);
    defer allocator.free(original);
    for (0..4096) |i| data[128 + i * 3072] ^= 1;
    data[data.len / 2] ^= 1;
    var delta_buf: std.ArrayList(u8) = .empty;
    defer delta_buf.deinit(allocator);
    const delta = (try buildGcStoredBaseDelta(
        allocator,
        .{ .entry_offset = 0, .payload_offset = 0, .kind = .blob, .size = data.len },
        stored_writer.written(),
        .{ .kind = .blob, .data = data },
        &delta_buf,
        .aligned,
    )) orelse return error.ExpectedDelta;
    const decoded = try objects.applyDelta(allocator, original, delta);
    defer allocator.free(decoded);
    try std.testing.expectEqualSlices(u8, data, decoded);
}

test "GC delta supports a prefix or interior insertion or removal" {
    const allocator = std.testing.allocator;
    const data = try allocator.alloc(u8, 1024 * 1024 + 1024);
    defer allocator.free(data);
    var prng = std.Random.DefaultPrng.init(41);
    prng.random().bytes(data);
    const inserted = data[0..1024];
    const shortened = data[inserted.len..];
    const middle = shortened.len / 2;
    const interior = try allocator.alloc(u8, data.len);
    defer allocator.free(interior);
    @memcpy(interior[0..middle], shortened[0..middle]);
    @memcpy(interior[middle..][0..inserted.len], inserted);
    @memcpy(interior[middle + inserted.len ..], shortened[middle..]);
    const second_insert_len = inserted.len * 2;
    const second = try allocator.alloc(u8, shortened.len + second_insert_len);
    defer allocator.free(second);
    @memcpy(second[0..middle], shortened[0..middle]);
    @memset(second[middle..][0..second_insert_len], 0xff);
    @memcpy(second[middle + second_insert_len ..], shortened[middle..]);
    const originals = [_][]u8{ shortened, data, shortened, interior, interior };
    const targets = [_][]u8{ data, shortened, interior, shortened, second };
    for (originals, targets) |original, target| {
        var stored_writer: std.Io.Writer.Allocating = .init(allocator);
        defer stored_writer.deinit();
        try writeZlibStored(&stored_writer.writer, original);
        var delta_buf: std.ArrayList(u8) = .empty;
        defer delta_buf.deinit(allocator);
        const delta = (try buildGcStoredBaseDelta(
            allocator,
            .{ .entry_offset = 0, .payload_offset = 0, .kind = .blob, .size = original.len },
            stored_writer.written(),
            .{ .kind = .blob, .data = target },
            &delta_buf,
            .aligned,
        )) orelse return error.ExpectedDelta;
        const decoded = try objects.applyDelta(allocator, original, delta);
        defer allocator.free(decoded);
        try std.testing.expectEqualSlices(u8, target, decoded);
    }
}

fn deltaBeatsRepeatLimit(delta: ?GcDelta, data: []const u8) bool {
    const selected = delta orelse return false;
    // The shortest dynamic match uses two bits per 258 bytes.
    // Leave room for the stored zlib framing, entry header, and base distance.
    return selected.instructions.len + 40 < data.len / 1032;
}

const PreparedGcObject = struct {
    object: Repo.Object,
    compressed: std.mem.Allocator.Error!?[]const u8,
};

fn prepareGcObject(
    repo: Repo,
    dir: std.Io.Dir,
    oid: objects.Oid,
    scratch: *std.ArrayList(u8),
    compressed_buffer: *std.ArrayList(u8),
) !PreparedGcObject {
    const name = objects.formatOid(oid);
    const obj = blk: {
        const child = try dir.openDir(repo.io, name[0..2], .{ .follow_symlinks = false });
        defer child.close(repo.io);
        const file = try child.openFile(repo.io, name[2..], .{ .follow_symlinks = false });
        defer file.close(repo.io);
        break :blk try repo.readLooseObject(file, oid, scratch, true);
    };
    return .{
        .object = obj,
        .compressed = compressGcObject(repo.allocator, obj.data, compressed_buffer),
    };
}

const GcReadResult = @typeInfo(@TypeOf(prepareGcObject)).@"fn".return_type.?;
const GcRequests = std.Io.Queue(objects.Oid);
const GcResults = std.Io.Queue(GcReadResult);

fn gcReadWorker(
    repo: Repo,
    dir: std.Io.Dir,
    requests: *GcRequests,
    results: *GcResults,
    scratch: *std.ArrayList(u8),
    compressed_buffer: *std.ArrayList(u8),
) void {
    defer results.close(repo.io);
    for (0..max_gc_batch / 2) |_| {
        const oid = requests.getOne(repo.io) catch return;
        const result = prepareGcObject(repo, dir, oid, scratch, compressed_buffer);
        results.putOne(repo.io, result) catch return;
    }
}

const default_gc_workers: usize = 5;
const max_gc_workers: usize = 23;
const fallback_gc_workers: usize = 15;

const GcWorkerSlot = struct {
    request_storage: [1]objects.Oid = undefined,
    result_storage: [1]GcReadResult = undefined,
    requests: GcRequests = undefined,
    results: GcResults = undefined,
    scratch: std.ArrayList(u8) = .empty,
    compressed_buffer: std.ArrayList(u8) = .empty,
    task: ?std.Io.Future(void) = null,

    fn start(self: *GcWorkerSlot, repo: Repo, dir: std.Io.Dir) bool {
        self.requests = .init(&self.request_storage);
        self.results = .init(&self.result_storage);
        self.task = repo.io.concurrent(gcReadWorker, .{ repo, dir, &self.requests, &self.results, &self.scratch, &self.compressed_buffer }) catch |err| switch (err) {
            error.ConcurrencyUnavailable => return false,
        };
        return true;
    }

    fn stop(self: *GcWorkerSlot, io: std.Io, allocator: std.mem.Allocator) void {
        self.requests.close(io);
        self.results.close(io);
        if (self.task) |*task| task.await(io);
        self.scratch.deinit(allocator);
        self.compressed_buffer.deinit(allocator);
    }
};

const BulkGcRead = struct {
    const batch_size: usize = 32;
    const Requests = std.Io.Queue([]const objects.Oid);
    const Results = std.Io.Queue(bool);

    request_storage: [1][]const objects.Oid = undefined,
    result_storage: [1]bool = undefined,
    requests: Requests = undefined,
    finished: Results = undefined,
    scratch: [batch_size]std.ArrayList(u8) = @splat(.empty),
    objects_read: [batch_size]?Repo.Object = @splat(null),
    task: ?std.Io.Future(void) = null,
    start_index: usize = 0,
    end_index: usize = 0,

    fn start(self: *BulkGcRead, repo: Repo, dir: std.Io.Dir, filter: ?pack.OidFilter) void {
        self.requests = .init(&self.request_storage);
        self.finished = .init(&self.result_storage);
        self.task = repo.io.concurrent(run, .{ self, repo, dir, filter }) catch |err| switch (err) {
            error.ConcurrencyUnavailable => return,
        };
    }

    fn stop(self: *BulkGcRead, io: std.Io, allocator: std.mem.Allocator) void {
        if (self.task) |*task| {
            self.requests.close(io);
            self.finished.close(io);
            task.await(io);
        }
        for (&self.scratch) |*scratch| scratch.deinit(allocator);
        self.* = .{};
    }

    fn schedule(self: *BulkGcRead, io: std.Io, oids: []const objects.Oid, after: usize) !void {
        if (self.task == null or oids.len - after <= batch_size) return;
        self.start_index = after + batch_size;
        self.end_index = self.start_index + @min(batch_size, oids.len - self.start_index);
        try self.requests.putOne(io, oids[self.start_index..self.end_index]);
    }

    fn objectAt(self: *BulkGcRead, io: std.Io, index: usize) !?Repo.Object {
        if (index < self.start_index or index >= self.end_index) return null;
        if (index == self.start_index) _ = try self.finished.getOne(io);
        return self.objects_read[index - self.start_index];
    }

    fn run(self: *BulkGcRead, repo: Repo, dir: std.Io.Dir, filter: ?pack.OidFilter) void {
        defer self.finished.close(repo.io);
        var open_shard: ?OpenShard = null;
        defer if (open_shard) |opened| opened.dir.close(repo.io);
        for (0..max_gc_batch / batch_size) |_| {
            const oids = self.requests.getOne(repo.io) catch return;
            self.readBatch(repo, dir, oids, filter, &open_shard);
            self.finished.putOne(repo.io, true) catch return;
        }
    }

    const OpenShard = struct {
        key: u8,
        dir: std.Io.Dir,
    };

    fn readBatch(self: *BulkGcRead, repo: Repo, dir: std.Io.Dir, oids: []const objects.Oid, filter: ?pack.OidFilter, open_shard: *?OpenShard) void {
        @memset(&self.objects_read, null);
        var index: usize = 0;
        while (index < oids.len) {
            const first = index;
            const key = oids[first][0];
            while (index < oids.len and oids[index][0] == key) : (index += 1) {}
            const shard = blk: {
                if (open_shard.*) |opened| {
                    if (opened.key == key) break :blk opened.dir;
                    opened.dir.close(repo.io);
                    open_shard.* = null;
                }
                const name = objects.formatOid(oids[first]);
                const child = dir.openDir(repo.io, name[0..2], .{ .follow_symlinks = false }) catch continue;
                open_shard.* = .{ .key = key, .dir = child };
                break :blk child;
            };
            for (first..index) |item| {
                const oid = oids[item];
                if (filter) |membership| {
                    if (membership.mayContain(&oid)) continue;
                }
                const name = objects.formatOid(oid);
                const file = shard.openFile(repo.io, name[2..], .{ .follow_symlinks = false }) catch continue;
                defer file.close(repo.io);
                self.objects_read[item] = repo.readSmallLooseObject(file, oid, &self.scratch[item]) catch null;
            }
        }
    }
};

fn shouldBulkPrefetch(oids: []const objects.Oid, batch_absent_from_packs: bool, filter: ?pack.OidFilter) bool {
    const min_bulk_objects = 256;
    if (oids.len < min_bulk_objects) return false;
    if (batch_absent_from_packs) return true;
    const membership = filter orelse return false;

    const sample_size = 128;
    const sample_stride = oids.len / sample_size;
    var possible_duplicates: usize = 0;
    for (0..sample_size) |sample| {
        if (membership.mayContain(&oids[sample * sample_stride])) possible_duplicates += 1;
    }
    return possible_duplicates <= sample_size / 4;
}

fn gcBatchAbsentFromPacks(filter: ?pack.OidFilter, oids: []const objects.Oid) bool {
    const membership = filter orelse return false;
    return switch (membership) {
        .bits => |table| table.hits == 0,
        .absent => |missing| missing.oids.len == oids.len,
    };
}

fn gcWorkerWindow(oids: []const objects.Oid, limit: usize, filter: ?pack.OidFilter) []const objects.Oid {
    const batch = oids[0..@min(limit, oids.len)];
    const membership = filter orelse return batch;
    for (batch, 0..) |*oid, index| {
        if (membership.mayContain(oid)) return batch[0..index];
    }
    return batch;
}

fn gcWorkerLimit(repo: Repo, dir: std.Io.Dir, oids: []const objects.Oid, filter: ?pack.OidFilter) !usize {
    const max_size_probes = 3;
    const sample = gcWorkerWindow(oids, max_size_probes, filter);
    if (sample.len < 2) return 0;
    const large_batch_threshold = 128;
    const large_batch = oids.len > large_batch_threshold;
    const first_limit = try gcObjectWorkerLimit(repo, dir, oids[0], large_batch);
    if (first_limit != 0) return @min(first_limit, oids.len - 1);

    // A few small objects can hide a substantial batch behind them.
    const max_mixed_batch = 16;
    if (oids.len >= 3 and oids.len <= max_mixed_batch) {
        for (sample[1..@min(oids.len - 1, sample.len)]) |oid| {
            if ((gcObjectWorkerLimit(repo, dir, oid, false) catch 0) != 0) return @min(default_gc_workers, oids.len - 1);
        }
    }
    return 0;
}

fn gcObjectWorkerLimit(repo: Repo, dir: std.Io.Dir, oid: objects.Oid, large_batch: bool) !usize {
    const name = objects.formatOid(oid);
    const shard = try dir.openDir(repo.io, name[0..2], .{ .follow_symlinks = false });
    defer shard.close(repo.io);
    const stat = try shard.statFile(repo.io, name[2..], .{ .follow_symlinks = false });
    const min_prefetch_file_bytes = 16 * 1024;
    const min_bulk_prefetch_file_bytes = 128 * 1024;
    if (large_batch and stat.size >= min_bulk_prefetch_file_bytes) return default_gc_workers;
    if (!large_batch and stat.size >= min_prefetch_file_bytes) return default_gc_workers;
    const min_probe_bytes: u64 = if (large_batch) 128 else 1024;
    if (stat.size < min_probe_bytes) return 0;
    const file = try shard.openFile(repo.io, name[2..], .{ .follow_symlinks = false });
    defer file.close(repo.io);
    const hint = (repo.looseSizeHint(file) catch return 0) orelse return 0;
    // Prefer bulk reads for this size range unless inflation adds substantial work.
    if (large_batch) {
        const min_medium_file_bytes = 64 * 1024;
        if ((stat.size < min_medium_file_bytes and hint < min_bulk_prefetch_file_bytes) or
            hint < stat.size + stat.size / 4) return 0;
        if (stat.size <= 4096 and hint >= 128 * 1024) {
            return if (hint <= 256 * 1024) max_gc_workers else fallback_gc_workers;
        }
        return default_gc_workers;
    }
    const min_prefetch_inflated_bytes = 2 * 1024 * 1024;
    return if (hint >= min_prefetch_inflated_bytes) default_gc_workers else 0;
}

pub const GcWorkerOptions = struct {
    spare_cpus: usize = 0,
    allocator: std.mem.Allocator,
    io: std.Io,
};

fn fillGcEntryCrcs(bytes: []const u8, entries: []IndexEntry) void {
    var end = bytes.len;
    var index = entries.len;
    while (index > 0) {
        index -= 1;
        const entry = &entries[index];
        entry.crc = packEntryCrc(bytes[entry.offset..end]);
        end = entry.offset;
    }
}

fn finalizeGcChecksums(bytes: []const u8, entries: []IndexEntry, background: std.Io) objects.Oid {
    if (background.concurrent(fillGcEntryCrcs, .{ bytes, entries })) |future| {
        var task = future;
        const digest = sha1.Sha1.hash(bytes);
        task.await(background);
        return digest;
    } else |err| switch (err) {
        error.ConcurrencyUnavailable => fillGcEntryCrcs(bytes, entries),
    }
    return sha1.Sha1.hash(bytes);
}

fn tryInstallStagedGcPack(repo: Repo, objects_dir: std.Io.Dir, bytes: []const u8, entries: []IndexEntry, fanout: *const [256]u32, io: std.Io, first_deferred: usize) !bool {
    objects_dir.createDir(repo.io, "pack", .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    const pack_dir = try objects_dir.openDir(repo.io, "pack", .{ .follow_symlinks = false });
    defer pack_dir.close(repo.io);
    var staged = try pack_dir.createFileAtomic(repo.io, "ugit-gc-incomplete", .{ .replace = true });
    defer staged.deinit(repo.io);
    var writer = io.concurrent(std.Io.File.writeStreamingAll, .{ staged.file, io, bytes }) catch |err| switch (err) {
        error.ConcurrencyUnavailable => return false,
    };
    const digest = finalizeGcChecksums(bytes, entries[first_deferred..], io);
    try writer.await(io);
    try staged.file.writeStreamingAll(repo.io, &digest);
    try installPack(repo, bytes, digest, entries, fanout, false, io, &staged);
    return true;
}

// Each verifier owns its pack handles, delta cache and read windows. A slot
// becomes true only after verifying the canonical object ID in a primary pack.
fn verifyGcRange(repo: Repo, oids: []const objects.Oid, candidates: pack.OidFilter, verified: []bool) void {
    var cache: pack.Cache = .init;
    cache.pack_subpath = repo.packs.pack_subpath;
    cache.gc_read_ahead = true;
    defer cache.deinit(repo.allocator, repo.io);
    var local = repo;
    local.packs = &cache;
    for (oids, verified) |oid, *slot| {
        if (!candidates.mayContain(&oid)) continue;
        const obj = (local.primaryPackedObjectVerified(oid) catch return) orelse continue;
        local.allocator.free(obj.data);
        slot.* = true;
    }
}

/// Verify likely duplicates together so reads from other packs do not
/// evict the current window. The caller owns the flags in original order.
fn verifyGcByPack(repo: Repo, oids: []const objects.Oid, candidates: pack.OidFilter, allocator: std.mem.Allocator) ![]bool {
    if (oids.len < 512 or oids.len > max_gc_batch or candidates.preferredPack(&oids[0]) == null) return &.{};
    var heads: [pack.max_packs]usize = @splat(oids.len);
    const next = try allocator.alloc(usize, oids.len);
    defer allocator.free(next);
    for (oids, 0..) |*oid, index| {
        if (!candidates.mayContain(oid)) continue;
        const hint = candidates.preferredPack(oid) orelse return error.InvalidIndex;
        if (hint >= heads.len) return error.InvalidIndex;
        next[index] = heads[hint];
        heads[hint] = index;
    }
    const verified = try allocator.alloc(bool, oids.len);
    errdefer allocator.free(verified);
    @memset(verified, false);
    for (heads, 0..) |head, hint| {
        var index = head;
        while (index < oids.len) {
            repo.packs.last_hit_pack = hint;
            if (try repo.primaryPackedObjectVerified(oids[index])) |obj| {
                repo.allocator.free(obj.data);
                verified[index] = true;
            }
            // Each link goes to a smaller index or the end sentinel.
            index = next[index];
        }
    }
    return verified;
}

// Partition the batch by verification work. Packed objects can be
// clustered in a few shards even when the loose objects are spread evenly.
fn gcVerificationSpan(oids: []const objects.Oid, candidates: pack.OidFilter, target: usize) usize {
    var found: usize = 0;
    for (oids, 0..) |*oid, index| {
        if (!candidates.mayContain(oid)) continue;
        found += 1;
        if (found == target) return index + 1;
    }
    return oids.len;
}

/// Caller frees the flags. Unverified slots follow the ordinary serial path.
fn verifyGcDuplicates(repo: Repo, oids: []const objects.Oid, filter: ?pack.OidFilter, spare: usize) ![]bool {
    const limit = 3;
    const candidates = filter orelse return &.{};
    const large_batch = switch (candidates) {
        .absent => |missing| missing.large_batch,
        .bits => |table| table.large_batch,
    };
    const min_chunk: usize = if (large_batch) 8 else 256;
    if (oids.len < 2 * min_chunk or spare == 0 or repo.packs.entries.items.len > 16) return &.{};
    const hits = switch (candidates) {
        .absent => |missing| try std.math.sub(usize, oids.len, missing.oids.len),
        .bits => |table| table.hits,
    };
    if (hits < 2 * min_chunk or (!large_batch and hits < oids.len / 2)) return &.{};
    if (oids.len > max_gc_batch) return error.Overflow;
    const verified = try repo.allocator.alloc(bool, oids.len);
    @memset(verified, false);
    var tasks: [limit]std.Io.Future(void) = @splat(.{ .any_future = null, .result = {} });
    const workers: usize = @min(spare, limit, hits / min_chunk - 1);
    var started: usize = 0;
    var remaining = oids;
    var slots = verified;
    for (tasks[0..workers]) |*task| {
        const chunk = if (large_batch and hits < oids.len)
            gcVerificationSpan(remaining, candidates, hits / (workers + 1))
        else
            oids.len / (workers + 1);
        task.* = repo.io.concurrent(verifyGcRange, .{ repo, remaining[0..chunk], candidates, slots[0..chunk] }) catch |err| switch (err) {
            error.ConcurrencyUnavailable => break,
        };
        started += 1;
        remaining = remaining[chunk..];
        slots = slots[chunk..];
    }
    if (started != 0) verifyGcRange(repo, remaining, candidates, slots);
    for (tasks[0..started]) |*task| task.await(repo.io);
    return verified;
}

/// Packs one bounded batch of loose objects when the configured count is exceeded.
/// Removes loose copies only after the replacement pack and index are installed.
pub fn autoGc(repo: Repo, threshold: usize, worker_options: ?GcWorkerOptions) !void {
    const dir = if (repo.objects_dir) |external|
        try external.openDir(repo.io, ".", .{ .iterate = true })
    else
        try repo.common.openDir(repo.io, "objects", .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(repo.io);

    var scan: GcScan = .{};
    defer scan.oids.deinit(repo.allocator);
    if (!try collectLooseGcObjects(repo, dir, threshold, &scan, worker_options)) return;
    const oids = scan.oids;

    const lock = dir.createFile(repo.io, gc_lock_name, .{ .exclusive = true }) catch |err| switch (err) {
        error.PathAlreadyExists => return,
        else => return err,
    };
    defer {
        lock.close(repo.io);
        dir.deleteFile(repo.io, gc_lock_name) catch |err| std.log.err("remove gc lock: {s}", .{@errorName(err)});
    }

    const old_read_ahead = repo.packs.gc_read_ahead;
    repo.packs.gc_read_ahead = true;
    defer repo.packs.gc_read_ahead = old_read_ahead;

    const can_use_workers = worker_options != null and builtin.cpu.arch == .x86_64;
    const filter = try repo.primaryPackFilter(if (can_use_workers) oids.items else &.{});
    defer if (filter) |allocated| allocated.deinit(repo.allocator);

    var out: std.Io.Writer.Allocating = .init(repo.allocator);
    defer out.deinit();
    var entries: []IndexEntry = &.{};
    defer repo.allocator.free(entries);
    var fanout: [256]u32 = @splat(0);
    var delta_bases: GcDeltaBases = .{};
    var delta_buffer: std.ArrayList(u8) = .empty;
    defer delta_buffer.deinit(repo.allocator);
    var compressed_buffer: std.ArrayList(u8) = .empty;
    defer compressed_buffer.deinit(repo.allocator);
    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(repo.allocator);
    var workers: [max_gc_workers]GcWorkerSlot = @splat(.{});
    const worker_allocator = if (worker_options) |options| options.allocator else repo.allocator;
    const worker_io = if (worker_options) |options| options.io else repo.io;
    var worker_repo = repo;
    worker_repo.allocator = worker_allocator;
    worker_repo.io = worker_io;
    const batch_absent_from_packs = repo.packs.entries.items.len == 0 or
        (can_use_workers and gcBatchAbsentFromPacks(filter, oids.items));
    const worker_filter = if (batch_absent_from_packs) null else filter;
    const can_prefetch_objects = can_use_workers and (batch_absent_from_packs or worker_filter != null);
    const spare_cpus = if (worker_options) |options| options.spare_cpus else 0;
    const verified: []bool = if (can_use_workers and !batch_absent_from_packs and repo.packs.entries.items.len > 16 and filter != null)
        try verifyGcByPack(repo, oids.items, filter orelse return error.InvalidIndex, worker_allocator)
    else if (can_use_workers and !batch_absent_from_packs)
        try verifyGcDuplicates(worker_repo, oids.items, filter, spare_cpus)
    else
        &.{};
    defer worker_allocator.free(verified);
    if (verified.len == oids.items.len and std.mem.allEqual(bool, verified, true)) {
        return removeGcLoose(repo.io, worker_io, dir, oids.items, spare_cpus);
    }
    const worker_ceiling = if (spare_cpus >= max_gc_workers) max_gc_workers else fallback_gc_workers;
    const requested_workers = if (can_prefetch_objects) try gcWorkerLimit(repo, dir, oids.items, worker_filter) else 0;
    const worker_limit = @min(worker_ceiling, requested_workers);
    var worker_count: usize = 0;
    defer {
        for (workers[0..worker_count]) |*worker| worker.stop(worker_io, worker_allocator);
    }
    for (workers[0..worker_limit]) |*worker| {
        if (!worker.start(worker_repo, dir)) break;
        worker_count += 1;
    }
    const min_staged_overlap_bytes = 2 * 1024 * 1024;
    const staged_entry_bytes = (min_staged_overlap_bytes - 1) / @max(oids.items.len, 1) + 1;
    var first_deferred: ?usize = null;
    var bulk: BulkGcRead = .{};
    defer bulk.stop(worker_io, worker_allocator);
    if (worker_options != null and worker_count == 0 and
        shouldBulkPrefetch(oids.items, batch_absent_from_packs, filter))
    {
        bulk.start(worker_repo, dir, if (batch_absent_from_packs) null else filter);
    }
    var may_start_workers = can_prefetch_objects and worker_limit == 0;
    var pending_index: usize = 0;
    var pending_count: usize = 0;
    var count: usize = 0;
    var new_count: usize = 0;
    var inflated_bytes: usize = 0;
    shards: while (count < oids.items.len) {
        const first = oids.items[count];
        var shard_dir: ?std.Io.Dir = null;
        defer if (shard_dir) |child| child.close(repo.io);
        while (count < oids.items.len and oids.items[count][0] == first[0]) : (count += 1) {
            const oid = oids.items[count];
            if (count == bulk.end_index) try bulk.schedule(worker_io, oids.items, count);
            const bulk_object = try bulk.objectAt(worker_io, count);
            if (count < verified.len and verified[count]) continue;
            if (!batch_absent_from_packs and (if (filter) |f| f.mayContain(&oid) else true)) {
                if (try repo.primaryPackedObjectVerified(oid)) |packed_object| {
                    repo.allocator.free(packed_object.data);
                    continue;
                }
            }
            if (entries.len == 0) {
                try checkGcPackCapacity(repo.io, dir);
                entries = try repo.allocator.alloc(IndexEntry, oids.items.len);
                try out.writer.writeAll("PACK");
                try out.writer.writeInt(u32, 2, .big);
                try out.writer.writeInt(u32, 0, .big);
            }
            const prepared: ?PreparedGcObject = if (pending_index < pending_count) blk: {
                const worker = &workers[pending_index];
                pending_index += 1;
                break :blk try (try worker.results.getOne(worker_io));
            } else null;
            const obj = if (prepared) |result| result.object else bulk_object orelse blk: {
                const next_objects = gcWorkerWindow(oids.items[count + 1 ..], worker_count, worker_filter);
                pending_count = next_objects.len;
                pending_index = 0;
                for (workers[0..pending_count], next_objects) |*worker, next_oid| {
                    try worker.requests.putOne(worker_io, next_oid);
                }
                const name = objects.formatOid(oid);
                const child = shard_dir orelse blk_dir: {
                    const opened = try dir.openDir(repo.io, name[0..2], .{ .follow_symlinks = false });
                    shard_dir = opened;
                    break :blk_dir opened;
                };
                const file = try child.openFile(repo.io, name[2..], .{ .follow_symlinks = false });
                defer file.close(repo.io);
                break :blk try repo.readLooseObject(file, oid, &scratch, true);
            };
            if (obj.data.len > max_gc_inflated_bytes - inflated_bytes) break :shards;
            const min_late_prefetch_bytes = 2 * 1024 * 1024;
            if (may_start_workers and obj.data.len >= min_late_prefetch_bytes and bulk_object == null) {
                const next_objects = gcWorkerWindow(oids.items[count + 1 ..], default_gc_workers, worker_filter);
                if (next_objects.len != 0 and (bulk.task == null or
                    ((gcObjectWorkerLimit(repo, dir, next_objects[0], false) catch 0) != 0)))
                {
                    may_start_workers = false;
                    if (bulk.task != null) bulk.stop(worker_io, worker_allocator);
                    for (workers[0..next_objects.len], next_objects) |*worker, next_oid| {
                        if (!worker.start(worker_repo, dir)) break;
                        worker_count += 1;
                        try worker.requests.putOne(worker_io, next_oid);
                    }
                    pending_count = worker_count;
                    pending_index = 0;
                }
            }
            const offset = out.written().len;
            const prefetched_compressed = if (prepared) |result| try result.compressed else null;
            const candidate_delta = if (prefetched_compressed == null)
                try delta_bases.match(repo.allocator, out.written(), obj, &delta_buffer)
            else
                null;
            const compressed = if (prepared != null)
                prefetched_compressed
            else if ((obj.data.len < gc_min_general_compress_bytes and candidate_delta != null) or
                deltaBeatsRepeatLimit(candidate_delta, obj.data))
                null
            else
                try compressGcObject(repo.allocator, obj.data, &compressed_buffer);
            const delta = if (compressed == null) candidate_delta else null;
            // Allow ten bytes each for the entry header and base distance, and twenty for the trailer.
            const stored_len = if (delta) |selected| selected.instructions.len else obj.data.len;
            const stored_overhead = (stored_len / gc_stored_block_bytes + 1) * 5 + 6;
            const encoded_size = if (compressed) |bytes| bytes.len else stored_len + stored_overhead;
            const overhead: usize = if (delta != null) 40 else 30;
            if (encoded_size + overhead > Repo.max_gc_pack_write_bytes - offset) break :shards;
            const min_parallel_crc_entry_bytes = 32 * 1024;
            if (first_deferred == null and worker_options != null and
                (encoded_size >= staged_entry_bytes or oids.items.len >= 4096 or
                    (oids.items.len >= 128 and (worker_count != 0 or encoded_size >= min_parallel_crc_entry_bytes))))
            {
                first_deferred = new_count;
            }
            if (delta) |selected| {
                try writeGcOfsDelta(&out.writer, offset - selected.base_offset, selected.instructions);
            } else if (compressed) |bytes| {
                try writePackObjectHeader(&out.writer, obj);
                try out.writer.writeAll(bytes);
            } else {
                try writePackObjectHeader(&out.writer, obj);
                delta_bases.remember(.{
                    .entry_offset = offset,
                    .payload_offset = out.written().len,
                    .kind = obj.kind,
                    .size = obj.data.len,
                }, obj.data);
                try writeZlibStored(&out.writer, obj.data);
            }
            const offset_u32 = std.math.cast(u32, offset) orelse return error.PackTooLarge;
            entries[new_count] = .{ .oid = oid, .offset = offset_u32, .crc = if (first_deferred != null) 0 else packEntryCrc(out.written()[offset..]) };
            fanout[oid[0]] += 1;
            inflated_bytes += obj.data.len;
            new_count += 1;
        }
    }
    if (count == 0) return error.PackTooLarge;
    if (count == oids.items.len and bulk.task != null) bulk.stop(worker_io, worker_allocator);
    if (new_count > 0) {
        for (workers[0..worker_count]) |*worker| worker.stop(worker_io, worker_allocator);
        worker_count = 0;
        const count_u32 = std.math.cast(u32, new_count) orelse return error.TooManyObjects;
        std.mem.writeInt(u32, out.written()[8..12], count_u32, .big);
        const installed = if (first_deferred) |start|
            out.written().len >= min_staged_overlap_bytes and
                try tryInstallStagedGcPack(repo, dir, out.written(), entries[0..new_count], &fanout, worker_io, start)
        else
            false;
        if (!installed) {
            const digest = if (first_deferred) |start|
                finalizeGcChecksums(out.written(), entries[start..new_count], worker_io)
            else
                sha1.Sha1.hash(out.written());
            try out.writer.writeAll(&digest);
            const parallel_sync: ?std.Io = if (worker_options != null) worker_io else null;
            try installPack(repo, out.written(), digest, entries[0..new_count], &fanout, false, parallel_sync, null);
        }
    }
    const cleanup_io = if (worker_options != null) worker_io else null;
    try removeGcLoose(repo.io, cleanup_io, dir, oids.items[0..count], spare_cpus);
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
