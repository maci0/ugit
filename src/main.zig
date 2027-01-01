// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const builtin = @import("builtin");
const cli = @import("cli.zig");

const max_stack_args: usize = 256;

fn needsThreadedIo(cmd: cli.Command) bool {
    return cmd == .status or
        cmd == .diff or
        (builtin.cpu.arch == .x86_64 and cmd == .gc) or
        cmd == .log or
        cmd == .ls_tree or
        cmd == .fetch or
        cmd == .pull or
        cmd == .push or
        cmd == .clone or
        cmd == .ls_remote or
        cmd == .update;
}

const EnvError = error{
    BogusConfigCount,
    TooManyConfigOverrides,
};

fn applyEnv(invocation: *cli.Invocation, environ: std.process.Environ) EnvError!void {
    const view = environ.block.view();
    var git_config_count_val: ?[]const u8 = null;
    for (view.slice) |raw| {
        const entry = std.mem.span(raw);
        const eq = std.mem.findScalar(u8, entry, '=') orelse continue;
        const key = entry[0..eq];
        const val = entry[eq + 1 ..];
        if (std.mem.eql(u8, key, "GIT_DIR")) {
            if (val.len > 0) invocation.git_dir_env = val;
        } else if (std.mem.eql(u8, key, "GIT_INDEX_FILE")) {
            if (val.len > 0) invocation.index_file_env = val;
        } else if (std.mem.eql(u8, key, "GIT_OBJECT_DIRECTORY")) {
            if (val.len > 0) invocation.object_dir_env = val;
        } else if (std.mem.eql(u8, key, "GIT_ALTERNATE_OBJECT_DIRECTORIES")) {
            if (val.len > 0) invocation.alt_object_dirs_env = val;
        } else if (std.mem.eql(u8, key, "GIT_CEILING_DIRECTORIES")) {
            if (val.len > 0) invocation.ceiling_dirs_env = val;
        } else if (std.mem.eql(u8, key, "GIT_CONFIG_GLOBAL")) {
            invocation.config_global_env = val;
        } else if (std.mem.eql(u8, key, "GIT_CONFIG_SYSTEM")) {
            invocation.config_system_env = val;
        } else if (std.mem.eql(u8, key, "GIT_CONFIG_NOSYSTEM")) {
            if (val.len > 0 and !std.mem.eql(u8, val, "0") and !std.ascii.eqlIgnoreCase(val, "false")) {
                invocation.config_nosystem_env = true;
            }
        } else if (std.mem.eql(u8, key, "HOME")) {
            if (val.len > 0) invocation.home_env = val;
        } else if (std.mem.eql(u8, key, "XDG_CONFIG_HOME")) {
            if (val.len > 0) invocation.xdg_config_home_env = val;
        } else if (std.mem.eql(u8, key, "GIT_LITERAL_PATHSPECS")) {
            if (std.mem.eql(u8, val, "1") or std.ascii.eqlIgnoreCase(val, "true")) {
                invocation.literal_pathspecs = true;
            }
        } else if (std.mem.eql(u8, key, "GITHUB_TOKEN")) {
            if (val.len > 0) invocation.github_token_env = val;
        } else if (std.mem.eql(u8, key, "GIT_CONFIG_COUNT")) {
            git_config_count_val = val;
        }
    }

    if (git_config_count_val) |cnt_str| {
        const cnt = std.fmt.parseInt(usize, cnt_str, 10) catch return error.BogusConfigCount;
        if (cnt > invocation.config_overrides.len) return error.TooManyConfigOverrides;
        var env_ovs: [32]cli.ConfigOverride = @splat(.{ .key = "", .value = "" });
        var env_count: usize = 0;
        var ci: usize = 0;
        while (ci < cnt) : (ci += 1) {
            if (env_count + invocation.config_override_count >= invocation.config_overrides.len) {
                return error.TooManyConfigOverrides;
            }
            var kbuf: [32]u8 = undefined;
            var vbuf: [32]u8 = undefined;
            const kname = std.mem.print(&kbuf, "GIT_CONFIG_KEY_{d}", .{ci}) catch continue;
            const vname = std.mem.print(&vbuf, "GIT_CONFIG_VALUE_{d}", .{ci}) catch continue;
            var k: ?[]const u8 = null;
            var v: []const u8 = "";
            for (view.slice) |raw| {
                const entry = std.mem.span(raw);
                const eq = std.mem.findScalar(u8, entry, '=') orelse continue;
                const ek = entry[0..eq];
                if (std.mem.eql(u8, ek, kname)) {
                    k = entry[eq + 1 ..];
                } else if (std.mem.eql(u8, ek, vname)) {
                    v = entry[eq + 1 ..];
                }
            }
            const key_val = k orelse continue;
            if (key_val.len > 0) {
                env_ovs[env_count] = .{ .key = key_val, .value = v };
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
}

pub fn main(init: std.process.Init.Minimal) !void {
    var stack_args: [max_stack_args][]const u8 = @splat("");
    var heap_args: std.ArrayList([]const u8) = .empty;
    defer heap_args.deinit(std.heap.smp_allocator);

    var arg_it = init.args.iterate();
    _ = arg_it.next(); // skip argv[0]
    var arg_count: usize = 0;
    var overflowed = false;
    while (arg_it.next()) |arg| {
        if (!overflowed) {
            if (arg_count < max_stack_args) {
                stack_args[arg_count] = arg;
                arg_count += 1;
            } else {
                try heap_args.ensureTotalCapacity(std.heap.smp_allocator, max_stack_args + 16);
                heap_args.appendSliceAssumeCapacity(stack_args[0..max_stack_args]);
                heap_args.appendAssumeCapacity(arg);
                overflowed = true;
            }
        } else {
            try heap_args.append(std.heap.smp_allocator, arg);
        }
    }
    const cli_args: []const []const u8 = if (overflowed) heap_args.items else stack_args[0..arg_count];

    var invocation = cli.parse(cli_args) catch |err| {
        switch (err) {
            error.UnsupportedCommand => {
                if (cli.commandToken(cli_args)) |cmd| {
                    std.debug.print("ugit: '{s}' is not an implemented git command. See 'ugit --help' or 'ugit --schema'.\n", .{cmd});
                } else {
                    std.debug.print("ugit: unsupported command. See 'ugit --help' or 'ugit --schema'.\n", .{});
                }
            },
            error.InvalidArguments => {
                if (cli.commandToken(cli_args)) |cmd| {
                    std.debug.print("ugit: invalid or unsupported arguments for '{s}'. See 'ugit --help' or 'ugit --schema'.\n", .{cmd});
                } else {
                    std.debug.print("ugit: invalid arguments. See 'ugit --help' or 'ugit --schema'.\n", .{});
                }
            },
        }
        std.process.exit(128);
    };
    applyEnv(&invocation, init.environ) catch |err| switch (err) {
        error.BogusConfigCount => {
            std.debug.print("fatal: bogus count in GIT_CONFIG_COUNT\n", .{});
            std.process.exit(128);
        },
        error.TooManyConfigOverrides => {
            std.debug.print("fatal: too many config overrides\n", .{});
            std.process.exit(128);
        },
    };

    var stack_buf: [262144]u8 = undefined;
    var bfa = std.heap.BufferFirstAllocator.init(&stack_buf, std.heap.smp_allocator);
    const gpa = bfa.allocator();
    var buffer: [32768]u8 = undefined;
    var threaded_st: std.Io.Threaded = .init_single_threaded;
    if (needsThreadedIo(invocation.command)) {
        var threaded: std.Io.Threaded = .init(std.heap.smp_allocator, .{ .environ = init.environ });
        defer threaded.deinit();
        const io = if (invocation.command == .gc) threaded_st.io() else threaded.io();
        var writer = std.Io.File.stdout().writer(io, &buffer);
        const allocator = if (invocation.command == .gc) gpa else std.heap.smp_allocator;
        const gc_worker: ?@import("transport.zig").GcWorkerOptions = if (invocation.command == .gc and threaded.async_limit != .nothing) .{
            .allocator = std.heap.smp_allocator,
            .io = threaded.io(),
            .spare_cpus = threaded.async_limit.toInt() orelse 0,
        } else null;
        const code = @import("commands.zig").run(allocator, io, invocation, &writer.interface, gc_worker) catch |err| {
            reportCommandError(err);
            std.process.exit(128);
        };
        try writer.interface.flush();
        if (code != 0) std.process.exit(code);
        return;
    }

    const io = threaded_st.io();
    var writer = std.Io.File.stdout().writer(io, &buffer);
    const code = @import("commands.zig").run(gpa, io, invocation, &writer.interface, null) catch |err| {
        reportCommandError(err);
        std.process.exit(128);
    };
    try writer.interface.flush();
    if (code != 0) std.process.exit(code);
}

fn reportCommandError(err: anyerror) void {
    switch (err) {
        error.NotAGitRepository => std.debug.print("fatal: not a git repository (or any of the parent directories): .git\n", .{}),
        error.NotInWorkTree => std.debug.print("fatal: this operation must be run in a work tree\n", .{}),
        error.InvalidObject, error.InvalidPack, error.InvalidIndex, error.InvalidPackChecksum, error.InvalidIndexChecksum, error.InvalidTree, error.InvalidCommit => std.debug.print("fatal: corrupt repository ({s})\n", .{@errorName(err)}),
        error.UnsupportedFormat, error.UnsupportedSort, error.UnsupportedTransport, error.UnsupportedCredentials, error.UnsupportedMergeReplay, error.UnsupportedPlatform => std.debug.print("fatal: {s}. See 'ugit --help' or 'ugit --schema'.\n", .{@errorName(err)}),
        else => std.debug.print("fatal: {s}\n", .{@errorName(err)}),
    }
}

test {
    _ = @import("cli.zig");
    _ = @import("objects.zig");
    _ = @import("Repo.zig");
    _ = @import("update.zig");
    _ = @import("commands.zig");
}
