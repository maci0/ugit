// SPDX-License-Identifier: GPL-3.0-only
//! Closed command grammar for the Moonraker/Phobos and microagent Git callers.
const std = @import("std");

pub const max_args: usize = 256;
pub const max_arg_bytes: usize = 4096;
pub const Command = enum {
    status,
    branch,
    config,
    remote,
    fetch,
    rev_parse,
    describe,
    rev_list,
    merge_base,
    log,
    for_each_ref,
    pull,
    checkout,
    reset,
    clone,
    cat_file,
    fsck,
    clean,
    diff,
    show,
    blame,
    ls_files,
    show_ref,
    tag,
};

pub const Invocation = struct {
    directory: []const u8,
    quote_path: bool = true,
    command: Command,
    args: []const []const u8,
};

pub const ParseError = error{ InvalidArguments, UnsupportedCommand };

const SplitArgs = struct {
    head: []const []const u8,
    tail: ?[]const []const u8,
};

/// The result borrows argv; no shell expansion or allocation is performed.
pub fn parse(argv: []const []const u8) ParseError!Invocation {
    if (argv.len == 0 or argv.len > max_args) return error.InvalidArguments;
    for (argv) |arg| {
        if (arg.len == 0 or arg.len > max_arg_bytes) return error.InvalidArguments;
        if (std.mem.findScalar(u8, arg, 0) != null) return error.InvalidArguments;
    }
    var index: usize = 0;
    var directory: []const u8 = ".";
    var quote_path: bool = true;
    while (index < argv.len) {
        const arg = argv[index];
        if (eq(arg, "-C")) {
            if (index + 1 >= argv.len) return error.InvalidArguments;
            directory = argv[index + 1];
            index += 2;
        } else if (eq(arg, "--no-pager")) {
            index += 1;
        } else if (eq(arg, "-c")) {
            if (index + 1 >= argv.len) return error.InvalidArguments;
            const setting = argv[index + 1];
            if (eq(setting, "core.quotePath=false")) {
                quote_path = false;
            } else if (eq(setting, "core.quotePath=true")) {
                quote_path = true;
            } else {
                return error.InvalidArguments;
            }
            index += 2;
        } else {
            break;
        }
    }
    if (index >= argv.len) return error.InvalidArguments;
    const name = argv[index];
    const command = inline for (@typeInfo(Command).@"enum".field_names) |field| {
        const spelling = comptime spellingOf(field);
        if (eq(name, &spelling)) break @field(Command, field);
    } else return error.UnsupportedCommand;
    const args = argv[index + 1 ..];
    try validate(command, args);
    return .{
        .directory = directory,
        .quote_path = quote_path,
        .command = command,
        .args = args,
    };
}

fn spellingOf(comptime name: []const u8) [name.len]u8 {
    var result: [name.len]u8 = @splat(0);
    for (name, 0..) |byte, i| result[i] = if (byte == '_') '-' else byte;
    return result;
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn isOneOf(value: []const u8, values: []const []const u8) bool {
    for (values) |candidate| if (eq(value, candidate)) return true;
    return false;
}

fn splitDashDash(args: []const []const u8) SplitArgs {
    for (args, 0..) |arg, i| {
        if (eq(arg, "--")) {
            return .{ .head = args[0..i], .tail = args[i + 1 ..] };
        }
    }
    return .{ .head = args, .tail = null };
}

fn isDecimalCount(value: []const u8) bool {
    if (value.len == 0) return false;
    for (value) |byte| {
        if (byte < '0' or byte > '9') return false;
    }
    _ = std.fmt.parseInt(usize, value, 10) catch return false;
    return true;
}

fn operands(args: []const []const u8, flags: []const []const u8, prefixes: []const []const u8) ParseError!usize {
    var count: usize = 0;
    for (args) |arg| {
        if (arg[0] != '-') {
            count += 1;
            continue;
        }
        if (isOneOf(arg, flags)) continue;
        var allowed = false;
        for (prefixes) |prefix| {
            if (std.mem.startsWith(u8, arg, prefix) and arg.len > prefix.len) allowed = true;
        }
        if (!allowed) return error.InvalidArguments;
    }
    return count;
}

fn validateLog(args: []const []const u8) ParseError!void {
    const split = splitDashDash(args);
    const has_oneline = isOneOf("--oneline", split.head);
    if (!has_oneline) {
        if (split.tail != null) return error.InvalidArguments;
        if (try operands(split.head, &.{}, &.{ "--format=", "--max-count=" }) != 1) {
            return error.InvalidArguments;
        }
        return;
    }
    var operand_count: usize = 0;
    var i: usize = 0;
    while (i < split.head.len) : (i += 1) {
        const arg = split.head[i];
        if (arg[0] != '-') {
            operand_count += 1;
            continue;
        }
        if (eq(arg, "--oneline") or eq(arg, "--no-color")) {
            continue;
        }
        if (eq(arg, "-n")) {
            if (i + 1 >= split.head.len) return error.InvalidArguments;
            if (!isDecimalCount(split.head[i + 1])) return error.InvalidArguments;
            i += 1;
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--max-count=") and arg.len > "--max-count=".len) {
            if (!isDecimalCount(arg["--max-count=".len..])) return error.InvalidArguments;
            continue;
        }
        return error.InvalidArguments;
    }
    if (operand_count > 1) return error.InvalidArguments;
}

fn validateBlame(args: []const []const u8) ParseError!void {
    const split = splitDashDash(args);
    var operand_count: usize = 0;
    var i: usize = 0;
    while (i < split.head.len) : (i += 1) {
        const arg = split.head[i];
        if (arg[0] != '-') {
            operand_count += 1;
            continue;
        }
        if (eq(arg, "-L")) {
            if (i + 1 >= split.head.len) return error.InvalidArguments;
            if (split.head[i + 1][0] == '-') return error.InvalidArguments;
            i += 1;
            continue;
        }
        return error.InvalidArguments;
    }
    if (split.tail) |tail| {
        if (operand_count > 1 or tail.len != 1) return error.InvalidArguments;
    } else {
        if (operand_count == 0 or operand_count > 2) return error.InvalidArguments;
    }
}

fn validateCheckout(args: []const []const u8) ParseError!void {
    if (args.len == 1 and args[0][0] != '-') return;
    if (args.len == 2 and eq(args[0], "-q") and args[1][0] != '-') return;
    if (args.len == 3 and eq(args[0], "-q") and eq(args[1], "--") and eq(args[2], ".")) return;
    var i: usize = 0;
    if (i < args.len and eq(args[i], "-q")) i += 1;
    if (i + 1 < args.len and eq(args[i], "-b") and args[i + 1][0] != '-') {
        const rest = args[i + 2 ..];
        if (rest.len == 0) return;
        if (rest.len == 1 and rest[0][0] != '-') return;
    }
    return error.InvalidArguments;
}

fn validate(command: Command, args: []const []const u8) ParseError!void {
    switch (command) {
        .status => {
            const split = splitDashDash(args);
            const has_porcelain = isOneOf("--porcelain", split.head);
            const has_short = isOneOf("--short", split.head);
            if (!has_porcelain and !has_short) return error.InvalidArguments;
            if (try operands(split.head, &.{ "--porcelain", "-b", "--ignored", "--short", "--branch" }, &.{}) != 0) {
                return error.InvalidArguments;
            }
        },
        .branch => {
            if (try operands(args, &.{ "--list", "--no-color", "-a", "--all", "-r", "--remotes" }, &.{}) != 0) {
                return error.InvalidArguments;
            }
        },
        .rev_parse => {
            if (args.len == 1) {
                if (args[0][0] != '-') return;
                if (isOneOf(args[0], &.{ "--show-toplevel", "--git-dir", "--is-inside-work-tree" })) return;
                return error.InvalidArguments;
            }
            if (args.len == 2) {
                if (eq(args[0], "--abbrev-ref") and eq(args[1], "HEAD")) return;
                if (eq(args[0], "--short") and args[1][0] != '-') return;
                if (std.mem.startsWith(u8, args[0], "--short=") and isDecimalCount(args[0]["--short=".len..]) and args[1][0] != '-') return;
            }
            return error.InvalidArguments;
        },
        .fetch => {
            if (try operands(args, &.{ "--all", "--prune", "--progress", "-p" }, &.{}) > 1) return error.InvalidArguments;
            if (args.len == 0) return error.InvalidArguments;
        },
        .describe => {
            if (try operands(args, &.{ "--tags", "--always", "--long", "--dirty" }, &.{"--abbrev="}) > 1) return error.InvalidArguments;
        },
        .rev_list => {
            if (args.len == 2 and eq(args[0], "--tags") and eq(args[1], "--max-count=1")) return;
            if (try operands(args, &.{"--count"}, &.{}) != 1 or !isOneOf("--count", args)) return error.InvalidArguments;
        },
        .merge_base => {
            if (args.len != 3 or !eq(args[0], "--is-ancestor")) return error.InvalidArguments;
        },
        .reset => {
            if (args.len != 2 or !eq(args[0], "--hard") or args[1][0] == '-') return error.InvalidArguments;
        },
        .checkout => try validateCheckout(args),
        .clean => {
            if (args.len == 1 and eq(args[0], "-fd")) return;
            if (args.len != 2 or !eq(args[0], "-d") or !eq(args[1], "-f")) return error.InvalidArguments;
        },
        .fsck => {
            if (args.len != 1 or !eq(args[0], "--full")) return error.InvalidArguments;
        },
        .cat_file => {
            if (args.len != 2) return error.InvalidArguments;
            const is_exists = eq(args[0], "-e") and std.mem.endsWith(u8, args[1], "^{commit}");
            const is_type = eq(args[0], "-t") and args[1][0] != '-';
            const is_size = eq(args[0], "-s") and args[1][0] != '-';
            const is_pretty = eq(args[0], "-p") and args[1][0] != '-';
            if (!is_exists and !is_type and !is_size and !is_pretty) return error.InvalidArguments;
        },
        .remote => {
            if (args.len == 0) return;
            if (args.len == 2 and eq(args[0], "get-url") and args[1][0] != '-') return;
            if (args.len != 3 or !eq(args[0], "set-url") or args[1][0] == '-') return error.InvalidArguments;
        },
        .pull => {
            const n = try operands(args, &.{ "--progress", "--rebase" }, &.{});
            if ((n != 0 and n != 2) or !isOneOf("--progress", args)) return error.InvalidArguments;
        },
        .clone => {
            if (args.len != 5 or !eq(args[0], "--branch") or !eq(args[2], "--filter=blob:none")) return error.InvalidArguments;
        },
        .log => try validateLog(args),
        .for_each_ref => {
            if (try operands(args, &.{}, &.{ "--count=", "--sort=", "--contains=", "--merged=", "--format=" }) != 1) return error.InvalidArguments;
        },
        .config => {
            if (args.len != 2 or !eq(args[0], "--get") or args[1][0] == '-') return error.InvalidArguments;
        },
        .diff => {
            const split = splitDashDash(args);
            const diff_flags: []const []const u8 = &.{
                "--no-color",
                "--cached",
                "--staged",
                "--stat",
                "--name-only",
                "--name-status",
            };
            if (try operands(split.head, diff_flags, &.{}) > 1) {
                return error.InvalidArguments;
            }
        },
        .show => {
            const split = splitDashDash(args);
            const show_flags: []const []const u8 = &.{
                "--no-color",
                "--stat",
                "--patch",
                "--pretty=tformat:%h %ad %s",
                "--date=iso-strict",
            };
            if (try operands(split.head, show_flags, &.{}) > 1) {
                return error.InvalidArguments;
            }
        },
        .blame => try validateBlame(args),
        .ls_files => {
            const split = splitDashDash(args);
            if (split.tail != null) {
                if (split.head.len != 0) return error.InvalidArguments;
            } else {
                _ = try operands(split.head, &.{}, &.{});
            }
        },
        .show_ref => {
            if (try operands(args, &.{ "--heads", "--tags" }, &.{}) != 0) return error.InvalidArguments;
        },
        .tag => {
            if (args.len == 0) return;
            if (args.len == 1 and (eq(args[0], "-l") or eq(args[0], "--list"))) return;
            return error.InvalidArguments;
        },
    }
}

test "accept caller commands and reject unrelated Git commands" {
    const parsed = try parse(&.{ "-C", "/repo", "fetch", "origin", "--prune", "--progress" });
    try std.testing.expectEqual(Command.fetch, parsed.command);
    try std.testing.expectEqualStrings("/repo", parsed.directory);
    try std.testing.expect(parsed.quote_path);
    try std.testing.expectError(error.UnsupportedCommand, parse(&.{"init"}));
    try std.testing.expectError(error.UnsupportedCommand, parse(&.{ "add", "." }));
    try std.testing.expectError(error.UnsupportedCommand, parse(&.{ "commit", "-m", "msg" }));
    try std.testing.expectError(error.UnsupportedCommand, parse(&.{ "push", "origin" }));
    try std.testing.expectError(error.UnsupportedCommand, parse(&.{ "merge", "main" }));
    try std.testing.expectError(error.UnsupportedCommand, parse(&.{ "rebase", "main" }));
    try std.testing.expectError(error.InvalidArguments, parse(&.{ "tag", "v1" }));
    try std.testing.expectError(error.InvalidArguments, parse(&.{ "reset", "--soft", "HEAD" }));
    try std.testing.expectError(error.InvalidArguments, parse(&.{ "-C", "/repo" }));
    try std.testing.expectError(error.InvalidArguments, parse(&.{ "status", "--porcelain", "a\x00b" }));
}

test "all command variants are validated" {
    const examples: []const []const []const u8 = &.{
        &.{ "status", "--porcelain", "-b" },
        &.{ "branch", "--list", "--no-color" },
        &.{ "config", "--get", "branch.main.remote" },
        &.{ "remote", "get-url", "origin" },
        &.{ "fetch", "--all", "-p" },
        &.{ "rev-parse", "--abbrev-ref", "HEAD" },
        &.{ "describe", "--tags", "--always", "--long", "--dirty", "--abbrev=8" },
        &.{ "rev-list", "HEAD..origin/main", "--count" },
        &.{ "merge-base", "--is-ancestor", "HEAD", "origin/main" },
        &.{ "log", "HEAD..origin/main", "--format=%H", "--max-count=100" },
        &.{ "for-each-ref", "--count=100", "--sort=-creatordate", "--contains=HEAD", "--merged=origin/main", "--format=%(refname)", "refs/tags" },
        &.{ "pull", "--progress" },
        &.{ "checkout", "-q", "--", "." },
        &.{ "reset", "--hard", "HEAD" },
        &.{ "clone", "--branch", "main", "--filter=blob:none", "https://example.invalid/repo.git", "backup" },
        &.{ "cat-file", "-e", "HEAD^{commit}" },
        &.{ "fsck", "--full" },
        &.{ "clean", "-fd" },
    };
    for (examples) |args| _ = try parse(args);
}

test "microagent global options and read-only command forms" {
    const unquoted = try parse(&.{
        "--no-pager",
        "-C",
        "/work",
        "-c",
        "core.quotePath=false",
        "status",
        "--short",
        "--branch",
        "--",
        ":(exclude,icase).env",
    });
    try std.testing.expectEqual(Command.status, unquoted.command);
    try std.testing.expectEqualStrings("/work", unquoted.directory);
    try std.testing.expect(!unquoted.quote_path);

    const requoted = try parse(&.{
        "-c",
        "core.quotePath=false",
        "-c",
        "core.quotePath=true",
        "--no-pager",
        "cat-file",
        "-t",
        "HEAD",
    });
    try std.testing.expectEqual(Command.cat_file, requoted.command);
    try std.testing.expect(requoted.quote_path);

    const examples: []const []const []const u8 = &.{
        &.{ "cat-file", "-t", "HEAD" },
        &.{ "status", "--short", "--branch" },
        &.{ "status", "--short", "--branch", "--" },
        &.{ "status", "--short", "--", ":(exclude,icase).env" },
        &.{ "log", "--oneline", "--no-color", "-n", "50" },
        &.{ "log", "--oneline", "--no-color", "-n", "5", "--" },
        &.{ "log", "--oneline", "--no-color", "--max-count=50", "HEAD", "--", ":(exclude,icase).env" },
        &.{ "diff", "--no-color", "--", ":(exclude,icase).env" },
        &.{ "diff", "--no-color", "HEAD", "--", "src/main.zig" },
        &.{ "diff", "--cached", "--no-color" },
        &.{ "diff", "--staged", "--stat" },
        &.{ "diff", "--name-only", "HEAD~1..HEAD" },
        &.{ "diff", "--name-status", "HEAD~1..HEAD" },
        &.{"diff"},
        &.{
            "show",
            "--no-color",
            "--stat",
            "--patch",
            "--pretty=tformat:%h %ad %s",
            "--date=iso-strict",
            "HEAD",
            "--",
            ":(exclude,icase)*.pem",
        },
        &.{ "show", "HEAD:src/main.zig" },
        &.{ "blame", "-L", "1,100", "HEAD", "--", "src/main.zig" },
        &.{ "blame", "-L", "1,100", "src/main.zig" },
        &.{ "blame", "HEAD", "src/main.zig" },
        &.{ "blame", "--", "src/main.zig" },
        &.{ "rev-parse", "--show-toplevel" },
        &.{ "rev-parse", "--git-dir" },
        &.{ "rev-parse", "--is-inside-work-tree" },
        &.{ "rev-parse", "--short", "HEAD" },
        &.{ "rev-parse", "--short=10", "HEAD" },
        &.{"ls-files"},
        &.{ "ls-files", "--", "src" },
        &.{ "cat-file", "-s", "HEAD" },
        &.{ "cat-file", "-p", "HEAD" },
        &.{"show-ref"},
        &.{ "show-ref", "--heads" },
        &.{ "show-ref", "--tags" },
        &.{ "branch", "-a", "--no-color" },
        &.{ "branch", "-r", "--no-color" },
        &.{"tag"},
        &.{ "tag", "-l" },
        &.{ "checkout", "-b", "feature" },
        &.{ "checkout", "-q", "-b", "feature", "HEAD~1" },
    };
    for (examples) |args| _ = try parse(args);

    try std.testing.expectError(error.InvalidArguments, parse(&.{"--no-pager"}));
    try std.testing.expectError(error.InvalidArguments, parse(&.{ "-c", "core.quotePath=false" }));
    try std.testing.expectError(error.InvalidArguments, parse(&.{ "-c", "user.name=test", "status", "--short" }));
    try std.testing.expectError(error.InvalidArguments, parse(&.{"-c"}));
    try std.testing.expectError(error.InvalidArguments, parse(&.{ "cat-file", "-t", "-bad" }));
    try std.testing.expectError(error.InvalidArguments, parse(&.{ "status", "--branch" }));
    try std.testing.expectError(error.InvalidArguments, parse(&.{ "log", "--oneline", "-n" }));
    try std.testing.expectError(error.InvalidArguments, parse(&.{ "log", "--oneline", "-n", "abc" }));
    try std.testing.expectError(error.InvalidArguments, parse(&.{ "log", "--oneline", "a", "b" }));
    try std.testing.expectError(error.InvalidArguments, parse(&.{ "diff", "--word-diff" }));
    try std.testing.expectError(error.InvalidArguments, parse(&.{ "diff", "a", "b" }));
    try std.testing.expectError(error.InvalidArguments, parse(&.{ "show", "--pretty=raw", "HEAD" }));
    try std.testing.expectError(error.InvalidArguments, parse(&.{ "show", "a", "b" }));
    try std.testing.expectError(error.InvalidArguments, parse(&.{"blame"}));
    try std.testing.expectError(error.InvalidArguments, parse(&.{ "blame", "-L" }));
    try std.testing.expectError(error.InvalidArguments, parse(&.{ "blame", "-L", "1,10" }));
    try std.testing.expectError(error.InvalidArguments, parse(&.{ "blame", "HEAD", "--" }));
    try std.testing.expectError(error.InvalidArguments, parse(&.{ "blame", "HEAD", "--", "a", "b" }));
    try std.testing.expectError(error.InvalidArguments, parse(&.{ "blame", "a", "b", "--", "c" }));
    try std.testing.expectError(error.InvalidArguments, parse(&.{ "blame", "a", "b", "c" }));
    try std.testing.expectError(error.InvalidArguments, parse(&.{ "checkout", "-b" }));
    try std.testing.expectError(error.InvalidArguments, parse(&.{ "rev-parse", "--short=abc", "HEAD" }));
    try std.testing.expectError(error.InvalidArguments, parse(&.{ "show-ref", "--verify" }));
}
