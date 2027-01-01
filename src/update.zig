// SPDX-License-Identifier: GPL-3.0-only
//! Pure-Zig `ugit update` / `ugit upgrade` self-updater.
//! Compares the running build with the latest GitHub release and, unless `--check`,
//! downloads the matching `.tar.gz` + `.sha256` sidecar, verifies SHA-256, extracts
//! `bin/ugit` in memory, and atomically replaces the running executable.
const std = @import("std");
const builtin = @import("builtin");

pub const current_version = "0.6.12";
const default_repo = "maci0/ugit";
const release_api_url = "https://api.github.com/repos/" ++ default_repo ++ "/releases/latest";

const max_api_bytes: usize = 2 * 1024 * 1024;
const max_sidecar_bytes: usize = 64 * 1024;
const max_archive_bytes: usize = 16 * 1024 * 1024;
const max_tar_bytes: usize = 16 * 1024 * 1024;
const max_tar_entries: usize = 1024;
const max_assets: usize = 128;
const max_redirects: usize = 5;
const max_host_len: usize = 253;

pub const usage_text =
    \\usage: ugit update [-c | --check] [-f | --force]
    \\       ugit update -h | --help | -V | --version
    \\
    \\Alias: ugit upgrade
    \\
    \\Options:
    \\  -c, --check    report the latest release without installing
    \\  -f, --force    reinstall even if already at the latest release
    \\  -h, --help     show this help text
    \\  -V, --version  show the running version
    \\
    \\Environment:
    \\  GITHUB_TOKEN   optional token to avoid GitHub API rate limits
    \\
;

pub const Options = struct {
    check: bool = false,
    force: bool = false,
    help: bool = false,
    version: bool = false,
};

pub fn parseOptions(args: []const []const u8) error{InvalidArguments}!Options {
    var opts: Options = .{};
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "-c") or std.mem.eql(u8, arg, "--check")) {
            opts.check = true;
        } else if (std.mem.eql(u8, arg, "-f") or std.mem.eql(u8, arg, "--force")) {
            opts.force = true;
        } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            opts.help = true;
        } else if (std.mem.eql(u8, arg, "-V") or std.mem.eql(u8, arg, "--version")) {
            opts.version = true;
        } else {
            return error.InvalidArguments;
        }
    }
    return opts;
}

const Version = struct {
    triple: [3]u64,
    prerelease: bool,
};

fn bareVersion(release: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, release, "v")) release[1..] else release;
}

pub fn sameRelease(running: []const u8, tag: []const u8) bool {
    return std.mem.eql(u8, bareVersion(running), bareVersion(tag));
}

pub fn parseVersion(release: []const u8) ?Version {
    const v = bareVersion(release);
    if (v.len == 0) return null;
    const cut = std.mem.findAny(u8, v, "-+") orelse v.len;
    if (cut == 0) return null;
    var out: Version = .{
        .triple = .{ 0, 0, 0 },
        .prerelease = cut != v.len and v[cut] == '-',
    };
    var it = std.mem.splitScalar(u8, v[0..cut], '.');
    var n: usize = 0;
    while (it.next()) |comp| {
        if (n >= out.triple.len or comp.len == 0) return null;
        var val: u64 = 0;
        for (comp) |ch| {
            if (ch < '0' or ch > '9') return null;
            const digit: u64 = ch - '0';
            if (val > (std.math.maxInt(u64) - digit) / 10) return null;
            val = val * 10 + digit;
        }
        out.triple[n] = val;
        n += 1;
    }
    return out;
}

pub fn compareVersions(running: []const u8, tag: []const u8) std.math.Order {
    const a = parseVersion(running) orelse return .eq;
    const b = parseVersion(tag) orelse return .eq;
    for (a.triple, b.triple) |an, bn| {
        if (an != bn) return if (an < bn) .lt else .gt;
    }
    if (a.prerelease != b.prerelease) return if (a.prerelease) .lt else .gt;
    return .eq;
}

fn isValidDnsHost(host: []const u8) bool {
    if (host.len == 0 or host.len > max_host_len) return false;
    if (host[0] == '.' or host[host.len - 1] == '.') return false;
    var prev_dot = false;
    for (host) |ch| {
        if (ch == '.') {
            if (prev_dot) return false;
            prev_dot = true;
        } else if (std.ascii.isAlphanumeric(ch) or ch == '-') {
            prev_dot = false;
        } else {
            return false;
        }
    }
    return true;
}

fn asciiLabelSuffix(host: []const u8, suffix: []const u8) bool {
    if (host.len <= suffix.len) return false;
    const prefix_len = host.len - suffix.len;
    if (host[prefix_len - 1] != '.') return false;
    return std.ascii.eqlIgnoreCase(host[prefix_len..], suffix);
}

fn hostTrusted(host: []const u8) bool {
    if (!isValidDnsHost(host)) return false;
    if (std.ascii.eqlIgnoreCase(host, "github.com")) return true;
    return asciiLabelSuffix(host, "githubusercontent.com") or asciiLabelSuffix(host, "github.com");
}

/// Requires `https://`, no userinfo/whitespace/backslash, valid DNS host/port,
/// and a `github.com`, `*.github.com`, or `*.githubusercontent.com` host.
pub fn trustedGithubUrl(url: []const u8) bool {
    const prefix = "https://";
    if (!std.ascii.startsWithIgnoreCase(url, prefix)) return false;
    const rest = url[prefix.len..];
    if (rest.len == 0) return false;
    var auth_end: usize = rest.len;
    var colon_at: ?usize = null;
    for (rest, 0..) |ch, i| {
        if (ch == '@' or ch == '\\' or ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n') return false;
        if (ch == '/' or ch == '?' or ch == '#') {
            if (auth_end == rest.len) auth_end = i;
        } else if (ch == ':') {
            if (auth_end == rest.len) {
                if (colon_at != null) return false;
                colon_at = i;
            }
        }
    }
    const authority = rest[0..auth_end];
    const host = if (colon_at) |c| blk: {
        const port = authority[c + 1 ..];
        if (port.len == 0 or port.len > 5) return false;
        for (port) |ch| {
            if (!std.ascii.isDigit(ch)) return false;
        }
        const port_num = std.fmt.parseInt(u16, port, 10) catch return false;
        if (port_num == 0) return false;
        break :blk authority[0..c];
    } else authority;
    return hostTrusted(host);
}

fn targetSuffix(arch: std.Target.Cpu.Arch, os: std.Target.Os.Tag) ![]const u8 {
    if (os != .linux) return error.UnsupportedPlatform;
    return switch (arch) {
        .x86_64 => "x86_64-linux-musl",
        .arm => "armv7-cortex-a7-linux-musleabihf",
        else => error.UnsupportedPlatform,
    };
}

fn formatAssetName(buf: []u8, tag: []const u8, arch: std.Target.Cpu.Arch, os: std.Target.Os.Tag) ![]const u8 {
    const suffix = try targetSuffix(arch, os);
    return std.mem.print(buf, "ugit-{s}-{s}.tar.gz", .{ tag, suffix }) catch return error.NameTooLong;
}

const ListedAsset = struct {
    name: []u8,
    url: []u8,
};

const Release = struct {
    tag: []u8,
    page: []u8,
    assets: []ListedAsset,

    fn deinit(self: *Release, allocator: std.mem.Allocator) void {
        allocator.free(self.tag);
        allocator.free(self.page);
        for (self.assets) |a| {
            allocator.free(a.name);
            allocator.free(a.url);
        }
        allocator.free(self.assets);
    }
};

fn parseReleaseJson(allocator: std.mem.Allocator, body: []const u8) !Release {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});
    defer parsed.deinit();
    const root = switch (parsed.value) {
        .object => |obj| obj,
        else => return error.MalformedRelease,
    };
    const tag_raw = switch (root.get("tag_name") orelse return error.MalformedRelease) {
        .string => |s| s,
        else => return error.MalformedRelease,
    };
    const page_raw = switch (root.get("html_url") orelse return error.MalformedRelease) {
        .string => |s| s,
        else => return error.MalformedRelease,
    };
    const arr = switch (root.get("assets") orelse return error.MalformedRelease) {
        .array => |a| a,
        else => return error.MalformedRelease,
    };

    const tag = try allocator.dupe(u8, tag_raw);
    errdefer allocator.free(tag);
    const page = try allocator.dupe(u8, page_raw);
    errdefer allocator.free(page);

    var list: std.ArrayList(ListedAsset) = .empty;
    errdefer {
        for (list.items) |a| {
            allocator.free(a.name);
            allocator.free(a.url);
        }
        list.deinit(allocator);
    }
    for (arr.items) |item| {
        if (list.items.len >= max_assets) break;
        if (item != .object) continue;
        const obj = item.object;
        const name_val = obj.get("name") orelse continue;
        if (name_val != .string) continue;
        const url_val = obj.get("browser_download_url") orelse continue;
        if (url_val != .string) continue;
        const name = try allocator.dupe(u8, name_val.string);
        errdefer allocator.free(name);
        const url = try allocator.dupe(u8, url_val.string);
        errdefer allocator.free(url);
        try list.append(allocator, .{ .name = name, .url = url });
    }
    return .{
        .tag = tag,
        .page = page,
        .assets = try list.toOwnedSlice(allocator),
    };
}

/// Parses a `<64-hex>  <filename>` (or `<64-hex> *<filename>`) SHA-256 sidecar.
pub fn parseSha256Sidecar(content: []const u8, expected_name: []const u8) ![32]u8 {
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len < 66) continue;
        const hex = line[0..64];
        var rest = line[64..];
        if (rest.len < 2 or (rest[0] != ' ' and rest[0] != '\t')) continue;
        rest = std.mem.trimStart(u8, rest, " \t");
        if (rest.len > 0 and rest[0] == '*') rest = rest[1..];
        if (!std.mem.eql(u8, rest, expected_name)) continue;
        var digest: [32]u8 = @splat(0);
        for (0..32) |i| {
            const hi = std.fmt.charToDigit(hex[i * 2], 16) catch return error.InvalidChecksumFile;
            const lo = std.fmt.charToDigit(hex[i * 2 + 1], 16) catch return error.InvalidChecksumFile;
            digest[i] = (@as(u8, hi) << 4) | lo;
        }
        return digest;
    }
    return error.InvalidChecksumFile;
}

pub fn verifySha256(bytes: []const u8, expected: [32]u8) !void {
    var actual: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &actual, .{});
    if (!std.mem.eql(u8, &actual, &expected)) return error.ChecksumMismatch;
}

fn parseTarOctal(field: []const u8) !usize {
    var trimmed = std.mem.trim(u8, field, " \x00");
    if (trimmed.len == 0) return 0;
    var val: usize = 0;
    while (trimmed.len > 0) : (trimmed = trimmed[1..]) {
        const ch = trimmed[0];
        if (ch < '0' or ch > '7') return error.InvalidArchive;
        const digit: usize = ch - '0';
        val = try std.math.add(usize, try std.math.mul(usize, val, 8), digit);
    }
    return val;
}

fn isAllZero(block: *const [512]u8) bool {
    for (block) |b| {
        if (b != 0) return false;
    }
    return true;
}

fn trimTarString(field: []const u8) []const u8 {
    const end = std.mem.findScalar(u8, field, 0) orelse field.len;
    return field[0..end];
}

/// Decompresses a `.tar.gz` release archive in memory and extracts `bin/ugit`.
/// Caller owns the returned ELF binary slice.
pub fn extractUgitFromTarGz(allocator: std.mem.Allocator, archive_gz: []const u8) ![]u8 {
    var in_reader = std.Io.Reader.fixed(archive_gz);
    var window_buf: [std.compress.flate.max_window_len]u8 = undefined;
    var decomp = std.compress.flate.Decompress.init(&in_reader, .gzip, &window_buf);
    const tar = decomp.reader.allocRemaining(allocator, .limited(max_tar_bytes + 1)) catch |err| switch (err) {
        error.StreamTooLong => return error.ArchiveTooLarge,
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidArchive,
    };
    defer allocator.free(tar);
    if (tar.len > max_tar_bytes) return error.ArchiveTooLarge;

    var pos: usize = 0;
    for (0..max_tar_entries) |_| {
        if (pos + 512 > tar.len) break;
        const hdr = tar[pos..][0..512];
        pos += 512;
        if (isAllZero(hdr)) break;
        const size = try parseTarOctal(hdr[124..136]);
        if (size > max_tar_bytes or size > tar.len - pos) return error.InvalidArchive;
        const typeflag = hdr[156];
        const name_part = trimTarString(hdr[0..100]);
        const prefix_part = trimTarString(hdr[345..500]);
        var full_buf: [256]u8 = undefined;
        const full_name = if (prefix_part.len > 0)
            std.mem.print(&full_buf, "{s}/{s}", .{ prefix_part, name_part }) catch return error.InvalidArchive
        else
            name_part;

        const is_reg = typeflag == 0 or typeflag == '0';
        const is_ugit = std.mem.eql(u8, full_name, "bin/ugit") or std.mem.eql(u8, full_name, "./bin/ugit");
        if (is_reg and is_ugit) {
            const payload = tar[pos..][0..size];
            if (payload.len < 4 or !std.mem.eql(u8, payload[0..4], "\x7fELF")) {
                return error.InvalidBinary;
            }
            return try allocator.dupe(u8, payload);
        }
        const padded = try std.math.add(usize, size, (512 - (size % 512)) % 512);
        if (padded > tar.len - pos) return error.InvalidArchive;
        pos += padded;
    }
    return error.BinaryNotFoundInArchive;
}

fn fetchGithubBytes(
    allocator: std.mem.Allocator,
    io: std.Io,
    url: []const u8,
    limit: usize,
    accept: []const u8,
    github_token: ?[]const u8,
) ![]u8 {
    if (!trustedGithubUrl(url)) return error.UntrustedUrl;
    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();

    var current_url = try allocator.dupe(u8, url);
    defer allocator.free(current_url);

    for (0..max_redirects + 1) |_| {
        if (!trustedGithubUrl(current_url)) return error.UntrustedUrl;
        const uri = try std.Uri.parse(current_url);
        var auth_buf: [512]u8 = undefined;
        var extra_headers_buf: [3]std.http.Header = undefined;
        var extra_len: usize = 0;
        extra_headers_buf[extra_len] = .{ .name = "Accept", .value = accept };
        extra_len += 1;
        extra_headers_buf[extra_len] = .{ .name = "User-Agent", .value = "ugit/" ++ current_version };
        extra_len += 1;
        if (github_token) |tok| {
            const is_api = std.ascii.startsWithIgnoreCase(current_url, "https://api.github.com/");
            if (is_api and tok.len > 0) {
                if (std.mem.print(&auth_buf, "Bearer {s}", .{tok})) |auth_val| {
                    extra_headers_buf[extra_len] = .{ .name = "Authorization", .value = auth_val };
                    extra_len += 1;
                } else |_| {}
            }
        }

        var req = try client.request(.GET, uri, .{
            .keep_alive = false,
            .redirect_behavior = .unhandled,
            .headers = .{ .accept_encoding = .omit },
            .extra_headers = extra_headers_buf[0..extra_len],
        });
        defer req.deinit();
        try req.sendBodiless();

        var header_buf: [16384]u8 = undefined;
        var response = try req.receiveHead(&header_buf);
        const status_code = @backingInt(response.head.status);
        if (status_code >= 300 and status_code < 400) {
            const loc = response.head.location orelse return error.HttpRedirectMissingLocation;
            const next_url = try allocator.dupe(u8, loc);
            allocator.free(current_url);
            current_url = next_url;
            continue;
        }
        if (response.head.status != .ok) {
            std.debug.print("ugit update: GitHub returned HTTP {d}\n", .{status_code});
            return error.HttpStatus;
        }
        var read_buf: [16384]u8 = undefined;
        return response.reader(&read_buf).allocRemaining(allocator, .limited(limit));
    }
    return error.TooManyRedirects;
}

fn writeTempBinary(io: std.Io, dir: std.Io.Dir, tmp_name: []const u8, new_binary: []const u8) !void {
    const perms: std.Io.File.Permissions = @fromBackingInt(@intCast(@as(std.posix.mode_t, 0o755)));
    const file = try dir.createFile(io, tmp_name, .{ .exclusive = true, .permissions = perms });
    errdefer dir.deleteFile(io, tmp_name) catch |err| std.log.err("remove update temp: {s}", .{@errorName(err)});
    defer file.close(io);
    var wbuf: [16384]u8 = undefined;
    var writer = file.writer(io, &wbuf);
    try writer.interface.writeAll(new_binary);
    try writer.interface.flush();
    try file.sync(io);
}

fn atomicReplaceExecutable(io: std.Io, exe_path: []const u8, new_binary: []const u8) !void {
    const slash = std.mem.findScalarLast(u8, exe_path, '/') orelse return error.InvalidExecutablePath;
    const dir_path = if (slash == 0) "/" else exe_path[0..slash];
    const base_name = exe_path[slash + 1 ..];
    if (base_name.len == 0) return error.InvalidExecutablePath;

    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{});
    defer dir.close(io);

    const pid: usize = if (builtin.os.tag == .linux) (std.math.cast(usize, std.os.linux.getpid()) orelse 0) else 0;
    var tmp_buf: [256]u8 = undefined;
    const tmp_name = std.mem.print(&tmp_buf, ".{s}.ugit-update-{d}.tmp", .{ base_name, pid }) catch return error.NameTooLong;

    try writeTempBinary(io, dir, tmp_name, new_binary);
    var renamed = false;
    defer if (!renamed) dir.deleteFile(io, tmp_name) catch |err| std.log.err("remove update temp: {s}", .{@errorName(err)});
    try std.Io.Dir.rename(dir, tmp_name, dir, base_name, io);
    renamed = true;
}

pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    args: []const []const u8,
    github_token: ?[]const u8,
    output: *std.Io.Writer,
) !u8 {
    const opts = try parseOptions(args);
    if (opts.help) {
        try output.writeAll(usage_text);
        return 0;
    }
    if (opts.version) {
        try output.writeAll("git version 2.47.0 (ugit " ++ current_version ++ ")\n");
        return 0;
    }

    const api_body = try fetchGithubBytes(
        allocator,
        io,
        release_api_url,
        max_api_bytes,
        "application/vnd.github+json",
        github_token,
    );
    defer allocator.free(api_body);

    var release = try parseReleaseJson(allocator, api_body);
    defer release.deinit(allocator);

    const cmp = compareVersions(current_version, release.tag);
    const up_to_date = sameRelease(current_version, release.tag) or cmp == .gt;

    if (opts.check) {
        if (up_to_date) {
            try output.print("ugit {s} is up to date (latest {s})\n", .{ current_version, release.tag });
        } else {
            try output.print("ugit {s} -> {s} available: {s}\n", .{ current_version, release.tag, release.page });
        }
        return 0;
    }

    if (up_to_date and !opts.force) {
        try output.print("ugit {s} is already up to date (latest {s})\n", .{ current_version, release.tag });
        return 0;
    }

    var asset_buf: [128]u8 = undefined;
    const asset_name = try formatAssetName(&asset_buf, release.tag, builtin.cpu.arch, builtin.os.tag);
    var sidecar_buf: [140]u8 = undefined;
    const sidecar_name = std.mem.print(&sidecar_buf, "{s}.sha256", .{asset_name}) catch return error.NameTooLong;

    var asset_url: ?[]const u8 = null;
    var sidecar_url: ?[]const u8 = null;
    for (release.assets) |asset| {
        if (asset_url == null and std.mem.eql(u8, asset.name, asset_name)) asset_url = asset.url;
        if (sidecar_url == null and std.mem.eql(u8, asset.name, sidecar_name)) sidecar_url = asset.url;
        if (asset_url != null and sidecar_url != null) break;
    }
    const dl_url = asset_url orelse return error.ReleaseAssetNotFound;
    const sum_url = sidecar_url orelse return error.ChecksumAssetNotFound;

    const sidecar_bytes = try fetchGithubBytes(allocator, io, sum_url, max_sidecar_bytes, "application/octet-stream", null);
    defer allocator.free(sidecar_bytes);
    const expected_sha = try parseSha256Sidecar(sidecar_bytes, asset_name);

    const archive_bytes = try fetchGithubBytes(allocator, io, dl_url, max_archive_bytes, "application/octet-stream", null);
    defer allocator.free(archive_bytes);
    try verifySha256(archive_bytes, expected_sha);

    const new_bin = try extractUgitFromTarGz(allocator, archive_bytes);
    defer allocator.free(new_bin);

    var exe_buf: [4096]u8 = undefined;
    const exe_len = try std.Io.Dir.cwd().readLink(io, "/proc/self/exe", &exe_buf);
    const raw_exe_path = exe_buf[0..exe_len];
    const exe_path = if (std.mem.endsWith(u8, raw_exe_path, " (deleted)"))
        raw_exe_path[0 .. raw_exe_path.len - " (deleted)".len]
    else
        raw_exe_path;

    try atomicReplaceExecutable(io, exe_path, new_bin);
    try output.print("Installed {s} to {s}\n", .{ release.tag, exe_path });
    return 0;
}

test "parseVersion and compareVersions order semantic versions and prereleases" {
    try std.testing.expect(sameRelease("0.5.0", "v0.5.0"));
    try std.testing.expectEqual(std.math.Order.lt, compareVersions("0.4.0", "v0.5.0"));
    try std.testing.expectEqual(std.math.Order.eq, compareVersions("0.5.0", "v0.5.0"));
    try std.testing.expectEqual(std.math.Order.gt, compareVersions("0.6.0", "v0.5.0"));
    try std.testing.expectEqual(std.math.Order.lt, compareVersions("0.5.0-rc1", "v0.5.0"));
    try std.testing.expect(parseVersion("v1_0.0.0") == null);
    try std.testing.expect(parseVersion("") == null);
}

test "trustedGithubUrl accepts official GitHub hosts and rejects spoofed or non-HTTPS URLs" {
    try std.testing.expect(trustedGithubUrl("https://api.github.com/repos/maci0/ugit/releases/latest"));
    try std.testing.expect(trustedGithubUrl("https://github.com/maci0/ugit/releases/download/v0.5.0/a.tar.gz"));
    try std.testing.expect(trustedGithubUrl("https://objects.githubusercontent.com/github-production-release-asset/foo"));
    try std.testing.expect(!trustedGithubUrl("http://github.com/maci0/ugit"));
    try std.testing.expect(!trustedGithubUrl("https://evilgithub.com/maci0/ugit"));
    try std.testing.expect(!trustedGithubUrl("https://user@github.com/maci0/ugit"));
    try std.testing.expect(!trustedGithubUrl("https://github.com/maci0/ugit bad"));
    try std.testing.expect(!trustedGithubUrl("https://evil.com?.github.com/x"));
    try std.testing.expect(!trustedGithubUrl("https://evil.com#.github.com/x"));
    try std.testing.expect(!trustedGithubUrl("https://evil.com\\@github.com/x"));
    try std.testing.expect(!trustedGithubUrl("https://github.com:99999/maci0/ugit"));
    try std.testing.expect(!trustedGithubUrl("https://github.com:+443/maci0/ugit"));
    try std.testing.expect(!trustedGithubUrl("https://github.com:4_43/maci0/ugit"));
}

test "parseSha256Sidecar, verifySha256, and extractUgitFromTarGz round-trip in memory" {
    const allocator = std.testing.allocator;
    const payload = "\x7fELFfake-ugit-binary-payload";

    // Build a minimal 1024-byte ustar tar containing bin/ugit + 2 zero blocks.
    var tar_buf: [2048]u8 = @splat(0);
    @memcpy(tar_buf[0..8], "bin/ugit");
    _ = try std.mem.print(tar_buf[124..135], "{o:0>11}", .{payload.len});
    tar_buf[156] = '0';
    @memcpy(tar_buf[257..262], "ustar");
    @memcpy(tar_buf[512..][0..payload.len], payload);

    // Gzip-compress the tar buffer.
    var gz_out: std.Io.Writer.Allocating = .init(allocator);
    defer gz_out.deinit();
    try gz_out.ensureUnusedCapacity(256);
    var window_buf: [std.compress.flate.max_window_len]u8 = undefined;
    var compressor = try std.compress.flate.Compress.init(&gz_out.writer, &window_buf, .gzip, .level_4);
    try compressor.writer.writeAll(&tar_buf);
    try compressor.finish();
    const gz_bytes = gz_out.written();

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(gz_bytes, &digest, .{});
    var sidecar_buf: [128]u8 = undefined;
    const sidecar = try std.mem.print(&sidecar_buf, "{x}  ugit-v0.5.0-x86_64-linux-musl.tar.gz\n", .{&digest});
    const parsed_sha = try parseSha256Sidecar(sidecar, "ugit-v0.5.0-x86_64-linux-musl.tar.gz");
    try verifySha256(gz_bytes, parsed_sha);

    const extracted = try extractUgitFromTarGz(allocator, gz_bytes);
    defer allocator.free(extracted);
    try std.testing.expectEqualStrings(payload, extracted);
}
