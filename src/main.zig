// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const cli = @import("cli.zig");

pub fn main(init: std.process.Init) !void {
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    var invocation = cli.parse(argv[1..]) catch |err| {
        std.debug.print("ugit: {s}\n", .{@errorName(err)});
        std.process.exit(128);
    };
    if (init.environ_map.get("GIT_DIR")) |gd| {
        if (gd.len > 0) invocation.git_dir_env = gd;
    }
    if (init.environ_map.get("GIT_INDEX_FILE")) |idx| {
        if (idx.len > 0) invocation.index_file_env = idx;
    }
    if (init.environ_map.get("GIT_LITERAL_PATHSPECS")) |lit| {
        if (std.mem.eql(u8, lit, "1") or std.ascii.eqlIgnoreCase(lit, "true")) {
            invocation.literal_pathspecs = true;
        }
    }
    if (init.environ_map.get("GITHUB_TOKEN")) |tok| {
        if (tok.len > 0) invocation.github_token_env = tok;
    }
    var buffer: [32768]u8 = undefined;
    var writer = std.Io.File.stdout().writer(init.io, &buffer);
    const code = @import("commands.zig").run(init.gpa, init.io, invocation, &writer.interface) catch |err| {
        switch (err) {
            error.InvalidObject, error.InvalidPack, error.InvalidIndex, error.InvalidPackChecksum, error.InvalidIndexChecksum, error.InvalidTree, error.InvalidCommit => std.debug.print("fatal: corrupt repository ({s})\n", .{@errorName(err)}),
            else => std.debug.print("fatal: {s}\n", .{@errorName(err)}),
        }
        std.process.exit(if (err == error.ConfigNotFound) 1 else 128);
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
