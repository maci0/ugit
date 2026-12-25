// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const cli = @import("cli.zig");

pub fn main(init: std.process.Init) !void {
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    const cli_args: []const []const u8 = if (argv.len > 1) argv[1..] else &.{};
    var invocation = cli.parse(cli_args) catch |err| {
        std.debug.print("ugit: {s}\n", .{@errorName(err)});
        std.process.exit(128);
    };
    if (init.environ_map.get("GIT_DIR")) |gd| {
        if (gd.len > 0) invocation.git_dir_env = gd;
    }
    if (init.environ_map.get("GIT_INDEX_FILE")) |idx| {
        if (idx.len > 0) invocation.index_file_env = idx;
    }
    if (init.environ_map.get("GIT_OBJECT_DIRECTORY")) |od| {
        if (od.len > 0) invocation.object_dir_env = od;
    }
    if (init.environ_map.get("GIT_ALTERNATE_OBJECT_DIRECTORIES")) |aod| {
        if (aod.len > 0) invocation.alt_object_dirs_env = aod;
    }
    if (init.environ_map.get("GIT_CEILING_DIRECTORIES")) |cd| {
        if (cd.len > 0) invocation.ceiling_dirs_env = cd;
    }
    if (init.environ_map.get("GIT_CONFIG_GLOBAL")) |cg| {
        invocation.config_global_env = cg;
    }
    if (init.environ_map.get("GIT_CONFIG_SYSTEM")) |cs| {
        invocation.config_system_env = cs;
    }
    if (init.environ_map.get("GIT_CONFIG_NOSYSTEM")) |ns| {
        if (ns.len > 0 and !std.mem.eql(u8, ns, "0") and !std.ascii.eqlIgnoreCase(ns, "false")) {
            invocation.config_nosystem_env = true;
        }
    }
    if (init.environ_map.get("HOME")) |home| {
        if (home.len > 0) invocation.home_env = home;
    }
    if (init.environ_map.get("XDG_CONFIG_HOME")) |xdg| {
        if (xdg.len > 0) invocation.xdg_config_home_env = xdg;
    }
    if (init.environ_map.get("GIT_LITERAL_PATHSPECS")) |lit| {
        if (std.mem.eql(u8, lit, "1") or std.ascii.eqlIgnoreCase(lit, "true")) {
            invocation.literal_pathspecs = true;
        }
    }
    if (init.environ_map.get("GITHUB_TOKEN")) |tok| {
        if (tok.len > 0) invocation.github_token_env = tok;
    }
    if (init.environ_map.get("GIT_CONFIG_COUNT")) |cnt_str| {
        const cnt = std.fmt.parseInt(usize, cnt_str, 10) catch {
            std.debug.print("fatal: bogus count in GIT_CONFIG_COUNT\n", .{});
            std.process.exit(128);
        };
        if (cnt > invocation.config_overrides.len) {
            std.debug.print("fatal: too many config overrides\n", .{});
            std.process.exit(128);
        }
        var env_ovs: [32]cli.ConfigOverride = @splat(.{ .key = "", .value = "" });
        var env_count: usize = 0;
        var ci: usize = 0;
        while (ci < cnt) : (ci += 1) {
            if (env_count + invocation.config_override_count >= invocation.config_overrides.len) {
                std.debug.print("fatal: too many config overrides\n", .{});
                std.process.exit(128);
            }
            var kbuf: [32]u8 = undefined;
            var vbuf: [32]u8 = undefined;
            const kname = std.mem.print(&kbuf, "GIT_CONFIG_KEY_{d}", .{ci}) catch continue;
            const vname = std.mem.print(&vbuf, "GIT_CONFIG_VALUE_{d}", .{ci}) catch continue;
            const k = init.environ_map.get(kname) orelse continue;
            const v = init.environ_map.get(vname) orelse "";
            if (k.len > 0) {
                env_ovs[env_count] = .{ .key = k, .value = v };
                env_count += 1;
            }
        }
        // Prepend GIT_CONFIG_COUNT entries before CLI -c overrides so -c takes higher precedence.
        if (env_count > 0) {
            const cli_count = invocation.config_override_count;
            var idx: usize = cli_count;
            while (idx > 0) {
                idx -= 1;
                invocation.config_overrides[idx + env_count] = invocation.config_overrides[idx];
            }
            @memcpy(invocation.config_overrides[0..env_count], env_ovs[0..env_count]);
            invocation.config_override_count = env_count + cli_count;
        }
    }
    var buffer: [32768]u8 = undefined;
    var writer = std.Io.File.stdout().writer(init.io, &buffer);
    const code = @import("commands.zig").run(init.gpa, init.io, invocation, &writer.interface) catch |err| {
        switch (err) {
            error.NotAGitRepository => std.debug.print("fatal: not a git repository (or any of the parent directories): .git\n", .{}),
            error.NotInWorkTree => std.debug.print("fatal: this operation must be run in a work tree\n", .{}),
            error.InvalidObject, error.InvalidPack, error.InvalidIndex, error.InvalidPackChecksum, error.InvalidIndexChecksum, error.InvalidTree, error.InvalidCommit => std.debug.print("fatal: corrupt repository ({s})\n", .{@errorName(err)}),
            else => std.debug.print("fatal: {s}\n", .{@errorName(err)}),
        }
        std.process.exit(128);
    };
    try writer.interface.flush();
    if (code != 0) std.process.exit(code);
}

test {
    _ = @import("cli.zig");
    _ = @import("objects.zig");
    _ = @import("Repo.zig");
    _ = @import("update.zig");
    _ = @import("commands.zig");
}
