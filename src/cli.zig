// SPDX-License-Identifier: GPL-3.0-only
//! Closed command grammar for the Moonraker/Phobos and microagent Git callers.
const std = @import("std");

pub const max_args: usize = 4096;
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
    gc,
    clean,
    diff,
    show,
    blame,
    ls_files,
    show_ref,
    tag,
    ls_tree,
    hash_object,
    @"switch",
    merge,
    symbolic_ref,
    check_ref_format,
    update_ref,
    write_tree,
    read_tree,
    add,
    commit,
    restore,
    worktree,
    rebase,
    cherry_pick,
    ls_remote,
    push,
    version,
    check_ignore,
    check_attr,
    init,
    rm,
    mv,
    update_index,
    stash,
    submodule,
    update,
    upgrade,
    help,
    schema,
};

pub const ConfigOverride = struct {
    key: []const u8,
    value: []const u8,
};

pub const Invocation = struct {
    directory: []const u8,
    quote_path: bool = true,
    literal_pathspecs: bool = false,
    excludes_file: ?[]const u8 = null,
    ignore_case: ?bool = null,
    git_dir_env: ?[]const u8 = null,
    index_file_env: ?[]const u8 = null,
    object_dir_env: ?[]const u8 = null,
    alt_object_dirs_env: ?[]const u8 = null,
    ceiling_dirs_env: ?[]const u8 = null,
    config_global_env: ?[]const u8 = null,
    config_system_env: ?[]const u8 = null,
    config_nosystem_env: bool = false,
    home_env: ?[]const u8 = null,
    xdg_config_home_env: ?[]const u8 = null,
    github_token_env: ?[]const u8 = null,
    config_overrides: [32]ConfigOverride = @splat(.{ .key = "", .value = "" }),
    config_override_count: usize = 0,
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
    var literal_pathspecs: bool = false;
    var excludes_file: ?[]const u8 = null;
    var ignore_case: ?bool = null;
    var config_overrides: [32]ConfigOverride = @splat(.{ .key = "", .value = "" });
    var config_override_count: usize = 0;

    while (index < argv.len) {
        const arg = argv[index];
        if (eq(arg, "-C")) {
            if (index + 1 >= argv.len) return error.InvalidArguments;
            directory = argv[index + 1];
            index += 2;
        } else if (eq(arg, "--no-pager") or eq(arg, "--no-optional-locks")) {
            index += 1;
        } else if (eq(arg, "--literal-pathspecs")) {
            literal_pathspecs = true;
            index += 1;
        } else if (eq(arg, "-c")) {
            if (index + 1 >= argv.len) return error.InvalidArguments;
            const setting = argv[index + 1];
            const eq_pos = std.mem.findScalar(u8, setting, '=') orelse return error.InvalidArguments;
            const key = setting[0..eq_pos];
            const val = setting[eq_pos + 1 ..];
            if (std.ascii.eqlIgnoreCase(key, "core.quotepath")) {
                if (std.ascii.eqlIgnoreCase(val, "false") or eq(val, "0")) {
                    quote_path = false;
                } else if (std.ascii.eqlIgnoreCase(val, "true") or eq(val, "1")) {
                    quote_path = true;
                } else {
                    return error.InvalidArguments;
                }
            } else if (std.ascii.eqlIgnoreCase(key, "core.fsmonitor") or
                std.ascii.eqlIgnoreCase(key, "safe.bareRepository") or
                std.ascii.eqlIgnoreCase(key, "diff.suppressBlankEmpty") or
                std.ascii.eqlIgnoreCase(key, "maintenance.auto") or
                std.ascii.eqlIgnoreCase(key, "gc.auto") or
                std.ascii.eqlIgnoreCase(key, "fetch.writeCommitGraph") or
                (std.ascii.eqlIgnoreCase(key, "credential.interactive") and std.ascii.eqlIgnoreCase(val, "false")) or
                (std.ascii.eqlIgnoreCase(key, "core.askPass") and val.len == 0))
            {
                // Accepted no-op overrides used by Paseo.
            } else if (std.ascii.eqlIgnoreCase(key, "core.excludesFile")) {
                excludes_file = val;
            } else if (std.ascii.eqlIgnoreCase(key, "core.ignoreCase")) {
                if (std.ascii.eqlIgnoreCase(val, "true") or eq(val, "1")) {
                    ignore_case = true;
                } else if (std.ascii.eqlIgnoreCase(val, "false") or eq(val, "0")) {
                    ignore_case = false;
                } else {
                    return error.InvalidArguments;
                }
            } else if (key.len > "url..insteadOf".len and
                std.ascii.startsWithIgnoreCase(key, "url.") and
                std.ascii.endsWithIgnoreCase(key, ".insteadOf"))
            {
                // Accepted url.<base>.insteadOf override.
            } else {
                return error.InvalidArguments;
            }
            if (config_override_count >= config_overrides.len) return error.InvalidArguments;
            config_overrides[config_override_count] = .{ .key = key, .value = val };
            config_override_count += 1;
            index += 2;
        } else {
            break;
        }
    }
    if (index >= argv.len) return error.InvalidArguments;
    const name = argv[index];
    if (eq(name, "--version")) {
        if (index + 1 != argv.len) return error.InvalidArguments;
        return .{
            .directory = directory,
            .quote_path = quote_path,
            .literal_pathspecs = literal_pathspecs,
            .excludes_file = excludes_file,
            .ignore_case = ignore_case,
            .config_overrides = config_overrides,
            .config_override_count = config_override_count,
            .command = .version,
            .args = &.{},
        };
    }
    if (eq(name, "--help") or eq(name, "-h")) {
        if (index + 1 != argv.len) return error.InvalidArguments;
        return .{
            .directory = directory,
            .quote_path = quote_path,
            .literal_pathspecs = literal_pathspecs,
            .excludes_file = excludes_file,
            .ignore_case = ignore_case,
            .config_overrides = config_overrides,
            .config_override_count = config_override_count,
            .command = .help,
            .args = &.{},
        };
    }
    if (eq(name, "--schema")) {
        if (index + 1 != argv.len) return error.InvalidArguments;
        return .{
            .directory = directory,
            .quote_path = quote_path,
            .literal_pathspecs = literal_pathspecs,
            .excludes_file = excludes_file,
            .ignore_case = ignore_case,
            .config_overrides = config_overrides,
            .config_override_count = config_override_count,
            .command = .schema,
            .args = &.{},
        };
    }
    const command = inline for (@typeInfo(Command).@"enum".field_names) |field| {
        const spelling = comptime spellingOf(field);
        if (eq(name, &spelling)) break @field(Command, field);
    } else return error.UnsupportedCommand;
    const args = argv[index + 1 ..];
    try validate(command, args);
    return .{
        .directory = directory,
        .quote_path = quote_path,
        .literal_pathspecs = literal_pathspecs,
        .excludes_file = excludes_file,
        .ignore_case = ignore_case,
        .config_overrides = config_overrides,
        .config_override_count = config_override_count,
        .command = command,
        .args = args,
    };
}

/// Returns the command token from `argv` after skipping recognized global options, or null.
pub fn commandToken(argv: []const []const u8) ?[]const u8 {
    var index: usize = 0;
    while (index < argv.len) {
        const arg = argv[index];
        if (eq(arg, "-C") or eq(arg, "-c")) {
            if (index + 1 >= argv.len) return null;
            index += 2;
        } else if (eq(arg, "--no-pager") or eq(arg, "--no-optional-locks") or eq(arg, "--literal-pathspecs")) {
            index += 1;
        } else {
            return arg;
        }
    }
    return null;
}

/// Writes human-readable usage and the full list of implemented commands.
pub fn writeHelp(version: []const u8, out: *std.Io.Writer) !void {
    try out.print(
        \\ugit {s} - static pure-Zig Git subset
        \\
        \\Usage:
        \\  ugit [global-options] <command> [args...]
        \\  ugit --help | -h | help
        \\  ugit --schema | schema
        \\  ugit --version | version
        \\
        \\Global options:
        \\  -C <path>              run as if started in <path>
        \\  -c <key>=<value>       override a supported config key
        \\  --no-pager             accepted no-op (ugit never pages)
        \\  --no-optional-locks    accepted no-op
        \\  --literal-pathspecs    treat pathspecs literally
        \\
        \\Supported commands:
        \\
    , .{version});
    inline for (@typeInfo(Command).@"enum".field_names) |field| {
        const spelling = comptime spellingOf(field);
        try out.print("  {s}\n", .{&spelling});
    }
    try out.writeAll("\nRun 'ugit --schema' for the machine-readable JSON command schema.\n");
}

/// Writes the machine-readable JSON schema of supported global options and commands.
pub fn writeSchema(version: []const u8, out: *std.Io.Writer) !void {
    try out.print(
        \\{{"name":"ugit","version":"{s}","global_options":["-C <path>","-c <key>=<value>","--no-pager","--no-optional-locks","--literal-pathspecs","--version","--help","-h","--schema"],"commands":[
    , .{version});
    inline for (@typeInfo(Command).@"enum".field_names, 0..) |field, i| {
        const spelling = comptime spellingOf(field);
        if (i > 0) try out.writeByte(',');
        try out.print("\"{s}\"", .{&spelling});
    }
    try out.writeAll("]}\n");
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
    if (args.len == 0) return error.InvalidArguments;
    const split = splitDashDash(args);
    var operand_count: usize = 0;
    var after_end_of_options = false;
    var has_mode_flag = false;
    var i: usize = 0;
    while (i < split.head.len) : (i += 1) {
        const arg = split.head[i];
        if (after_end_of_options) {
            operand_count += 1;
            continue;
        }
        if (eq(arg, "--end-of-options")) {
            after_end_of_options = true;
            continue;
        }
        if (arg[0] != '-') {
            operand_count += 1;
            continue;
        }
        if (isOneOf(arg, &.{
            "--oneline",
            "--no-color",
            "--stat",
            "--name-only",
            "--name-status",
            "-1",
            "--root",
            "--diff-merges=first-parent",
            "--no-show-signature",
            "--no-relative",
            "-z",
            "--raw",
            "--numstat",
            "-M",
        })) {
            has_mode_flag = true;
            continue;
        }
        if (eq(arg, "-n")) {
            if (i + 1 >= split.head.len) return error.InvalidArguments;
            if (!isDecimalCount(split.head[i + 1])) return error.InvalidArguments;
            has_mode_flag = true;
            i += 1;
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--max-count=") and arg.len > "--max-count=".len) {
            if (!isDecimalCount(arg["--max-count=".len..])) return error.InvalidArguments;
            has_mode_flag = true;
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--format=")) {
            has_mode_flag = true;
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--since=") and arg.len > "--since=".len) {
            has_mode_flag = true;
            continue;
        }
        return error.InvalidArguments;
    }
    if (!has_mode_flag) return error.InvalidArguments;
    if (operand_count > 1) return error.InvalidArguments;
}

fn validateRevList(args: []const []const u8) ParseError!void {
    if (args.len == 2 and eq(args[0], "--tags") and eq(args[1], "--max-count=1")) return;
    if (args.len == 3 and args[0][0] != '-' and eq(args[1], "--not") and eq(args[2], "--remotes")) return;
    if (isOneOf("--parents", args)) {
        var has_max = false;
        var ops: usize = 0;
        var after_eoo = false;
        for (args) |arg| {
            if (after_eoo) {
                ops += 1;
                continue;
            }
            if (eq(arg, "--end-of-options")) {
                after_eoo = true;
                continue;
            }
            if (eq(arg, "--parents")) continue;
            if (std.mem.startsWith(u8, arg, "--max-count=") and isDecimalCount(arg["--max-count=".len..])) {
                has_max = true;
                continue;
            }
            if (arg[0] != '-') {
                ops += 1;
                continue;
            }
            return error.InvalidArguments;
        }
        if (!has_max or ops != 1) return error.InvalidArguments;
        return;
    }
    if (isOneOf("--left-right", args)) {
        if (!isOneOf("--count", args)) return error.InvalidArguments;
        if (try operands(args, &.{ "--count", "--left-right" }, &.{}) != 1) {
            return error.InvalidArguments;
        }
        for (args) |arg| {
            if (arg[0] != '-' and std.mem.find(u8, arg, "...") == null) {
                return error.InvalidArguments;
            }
        }
        return;
    }
    if (try operands(args, &.{"--count"}, &.{}) != 1 or !isOneOf("--count", args)) {
        return error.InvalidArguments;
    }
}

fn validateBranch(args: []const []const u8) ParseError!void {
    if (args.len == 1 and eq(args[0], "--show-current")) return;
    if (args.len >= 2 and eq(args[0], "--set-upstream-to") and args[1][0] != '-') {
        if (args.len == 2 or (args.len == 3 and args[2][0] != '-')) return;
        return error.InvalidArguments;
    }
    if (args.len >= 1 and std.mem.startsWith(u8, args[0], "--set-upstream-to=") and args[0].len > "--set-upstream-to=".len) {
        if (args.len == 1 or (args.len == 2 and args[1][0] != '-')) return;
        return error.InvalidArguments;
    }
    if (args.len == 3 and eq(args[0], "--track") and args[1][0] != '-' and args[2][0] != '-') return;
    if (args.len > 0 and (eq(args[0], "-d") or eq(args[0], "-D"))) {
        var rest = args[1..];
        var saw_dash = false;
        if (rest.len > 0 and eq(rest[0], "--")) {
            saw_dash = true;
            rest = rest[1..];
        }
        if (rest.len == 0) return error.InvalidArguments;
        if (!saw_dash) {
            for (rest) |arg| {
                if (arg[0] == '-') return error.InvalidArguments;
            }
        }
        return;
    }
    if (args.len > 0 and eq(args[0], "-m")) {
        var rest = args[1..];
        var saw_dash = false;
        if (rest.len > 0 and eq(rest[0], "--")) {
            saw_dash = true;
            rest = rest[1..];
        }
        if (rest.len != 1 and rest.len != 2) return error.InvalidArguments;
        if (!saw_dash) {
            for (rest) |arg| {
                if (arg[0] == '-') return error.InvalidArguments;
            }
        }
        return;
    }
    const split = splitDashDash(args);
    const has_list = isOneOf("--list", split.head);
    const has_format = isOneOf("--format=%(refname:short)", split.head);
    if (has_format and !has_list) return error.InvalidArguments;
    if (split.tail != null and !has_list) return error.InvalidArguments;
    if (try operands(split.head, &.{
        "--list",
        "--no-color",
        "-a",
        "--all",
        "-r",
        "--remotes",
        "--format=%(refname:short)",
    }, &.{}) != 0) {
        return error.InvalidArguments;
    }
}

fn validateTag(args: []const []const u8) ParseError!void {
    if (args.len == 0) return;
    if (args.len == 1 and (eq(args[0], "-l") or eq(args[0], "--list"))) return;
    if (args.len == 1 and args[0][0] != '-') return;
    if (args.len == 2 and args[0][0] != '-' and args[1][0] != '-') return;
    if (args.len == 2 and eq(args[0], "-d") and args[1][0] != '-') return;

    var has_a = false;
    var has_m = false;
    var extra_operands: usize = 0;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(arg, "-a")) {
            if (has_a or i + 1 >= args.len or args[i + 1][0] == '-') return error.InvalidArguments;
            has_a = true;
            i += 1;
            continue;
        }
        if (eq(arg, "-m")) {
            if (has_m or i + 1 >= args.len) return error.InvalidArguments;
            has_m = true;
            i += 1;
            continue;
        }
        if (arg[0] != '-') {
            extra_operands += 1;
            continue;
        }
        return error.InvalidArguments;
    }
    if (!has_a or !has_m or extra_operands > 1) return error.InvalidArguments;
}

fn validateSwitch(args: []const []const u8) ParseError!void {
    const split = splitDashDash(args);
    var has_c = false;
    var has_detach = false;
    var head_operands: usize = 0;
    var i: usize = 0;
    while (i < split.head.len) : (i += 1) {
        const arg = split.head[i];
        if (eq(arg, "-q") or eq(arg, "--quiet")) continue;
        if (eq(arg, "--detach")) {
            has_detach = true;
            continue;
        }
        if (eq(arg, "-c")) {
            if (has_c or i + 1 >= split.head.len or split.head[i + 1][0] == '-') return error.InvalidArguments;
            has_c = true;
            i += 1;
            continue;
        }
        if (arg[0] != '-') {
            head_operands += 1;
            continue;
        }
        return error.InvalidArguments;
    }
    if (has_c and has_detach) return error.InvalidArguments;
    const tail_len: usize = if (split.tail) |tail| tail.len else 0;
    const total = head_operands + tail_len;
    if (has_c) {
        if (total > 1) return error.InvalidArguments;
        return;
    }
    if (total != 1) return error.InvalidArguments;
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
    const split = splitDashDash(args);
    var has_b = false;
    var has_detach = false;
    var head_operands: usize = 0;
    var i: usize = 0;
    while (i < split.head.len) : (i += 1) {
        const arg = split.head[i];
        if (eq(arg, "-q") or eq(arg, "--quiet") or eq(arg, "-f") or eq(arg, "--force") or eq(arg, "--track") or eq(arg, "--no-track")) continue;
        if (eq(arg, "--detach")) {
            has_detach = true;
            continue;
        }
        if (eq(arg, "-b")) {
            if (has_b or i + 1 >= split.head.len or split.head[i + 1][0] == '-') return error.InvalidArguments;
            has_b = true;
            i += 1;
            continue;
        }
        if (arg[0] != '-') {
            head_operands += 1;
            continue;
        }
        return error.InvalidArguments;
    }
    if (has_b and has_detach) return error.InvalidArguments;
    if (split.tail) |tail| {
        if (tail.len > 0 and !has_b and !has_detach and head_operands == 0) return;
        if (tail.len != 0) return error.InvalidArguments;
    }
    if (has_b) {
        if (head_operands > 1) return error.InvalidArguments;
        return;
    }
    if (head_operands != 1) return error.InvalidArguments;
}

fn validateRevParse(args: []const []const u8) ParseError!void {
    if (args.len == 0) return error.InvalidArguments;
    if (args.len == 1 and args[0][0] != '-') return;
    // Multi-flag or single-flag path/repo metadata queries.
    {
        var all_meta = true;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (isOneOf(arg, &.{
                "--show-toplevel",
                "--git-dir",
                "--absolute-git-dir",
                "--git-common-dir",
                "--is-inside-work-tree",
                "--path-format=absolute",
            })) continue;
            if (eq(arg, "--git-path")) {
                if (i + 1 >= args.len or args[i + 1][0] == '-') return error.InvalidArguments;
                i += 1;
                continue;
            }
            all_meta = false;
            break;
        }
        if (all_meta) return;
    }
    if (args.len == 2) {
        if (eq(args[0], "--abbrev-ref") and eq(args[1], "HEAD")) return;
        if (eq(args[0], "--symbolic-full-name") and args[1][0] != '-') return;
        if (eq(args[0], "--short") and args[1][0] != '-') return;
        if (std.mem.startsWith(u8, args[0], "--short=") and isDecimalCount(args[0]["--short=".len..]) and args[1][0] != '-') return;
    }

    var has_verify = false;
    var operand_count: usize = 0;
    for (args, 0..) |arg, i| {
        if (eq(arg, "--end-of-options")) {
            if (!has_verify or operand_count != 0) return error.InvalidArguments;
            if (args.len - (i + 1) != 1) return error.InvalidArguments;
            return;
        }
        if (arg[0] != '-') {
            operand_count += 1;
            continue;
        }
        if (eq(arg, "--verify")) {
            has_verify = true;
            continue;
        }
        if (eq(arg, "--quiet") or eq(arg, "-q")) {
            continue;
        }
        return error.InvalidArguments;
    }
    if (!has_verify or operand_count != 1) return error.InvalidArguments;
}

fn validateSymbolicRef(args: []const []const u8) ParseError!void {
    if (try operands(args, &.{ "-q", "--quiet", "--short" }, &.{}) != 1) return error.InvalidArguments;
}

fn validateUpdateRef(args: []const []const u8) ParseError!void {
    if (isOneOf("--stdin", args)) {
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (eq(arg, "--stdin") or eq(arg, "-z") or eq(arg, "--no-deref")) continue;
            if (eq(arg, "-m")) {
                if (i + 1 >= args.len) return error.InvalidArguments;
                i += 1;
                continue;
            }
            return error.InvalidArguments;
        }
        return;
    }
    var rest = args;
    if (rest.len > 0 and eq(rest[0], "--no-deref")) {
        rest = rest[1..];
    }
    if (rest.len == 0) return error.InvalidArguments;
    if (eq(rest[0], "-d")) {
        if (rest.len != 2 and rest.len != 3) return error.InvalidArguments;
        for (rest[1..]) |arg| {
            if (arg[0] == '-') return error.InvalidArguments;
        }
        return;
    }
    if (rest.len != 2 and rest.len != 3) return error.InvalidArguments;
    for (rest) |arg| {
        if (arg[0] == '-') return error.InvalidArguments;
    }
}

fn validateFetch(args: []const []const u8) ParseError!void {
    if (args.len == 0) return error.InvalidArguments;
    const split = splitDashDash(args);
    const has_all = isOneOf("--all", split.head);
    const head_ops = try operands(split.head, &.{
        "--all",
        "--prune",
        "--progress",
        "-p",
        "--quiet",
        "-q",
        "--no-tags",
        "--dry-run",
        "--porcelain",
        "--no-recurse-submodules",
        "--force",
        "-f",
    }, &.{});
    const tail_len: usize = if (split.tail) |tail| tail.len else 0;
    const total = head_ops + tail_len;
    if (has_all and total != 0) return error.InvalidArguments;
}

fn validateDiff(args: []const []const u8) ParseError!void {
    const split = splitDashDash(args);
    const diff_flags: []const []const u8 = &.{
        "--no-color",
        "--cached",
        "--staged",
        "--stat",
        "--shortstat",
        "--quiet",
        "-z",
        "--name-only",
        "--name-status",
        "--diff-filter=U",
        "--diff-filter=R",
        "--diff-filter=RC",
        "--no-renames",
        "--no-ext-diff",
        "--no-textconv",
        "--src-prefix=a/",
        "--dst-prefix=b/",
        "-M",
        "-w",
        "--patch",
        "--numstat",
        "--raw",
        "--no-abbrev",
        "--no-index",
    };
    var operand_count: usize = 0;
    var after_end_of_options = false;
    for (split.head) |arg| {
        if (after_end_of_options) {
            operand_count += 1;
            continue;
        }
        if (eq(arg, "--end-of-options")) {
            after_end_of_options = true;
            continue;
        }
        if (arg[0] != '-') {
            operand_count += 1;
            continue;
        }
        if (!isOneOf(arg, diff_flags)) return error.InvalidArguments;
    }
    if (operand_count > 2) return error.InvalidArguments;
}

fn validateAdd(args: []const []const u8) ParseError!void {
    const split = splitDashDash(args);
    const has_all = isOneOf("-A", split.head);
    const head_ops = try operands(split.head, &.{"-A"}, &.{});
    const tail_len: usize = if (split.tail) |tail| tail.len else 0;
    if (!has_all and head_ops + tail_len == 0) return error.InvalidArguments;
}

fn validateCommit(args: []const []const u8) ParseError!void {
    var has_m = false;
    var has_f = false;
    var has_amend = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(arg, "--no-verify") or eq(arg, "--quiet") or eq(arg, "-q")) continue;
        if (eq(arg, "--amend")) {
            has_amend = true;
            continue;
        }
        if (eq(arg, "-m")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            has_m = true;
            i += 1;
            continue;
        }
        if (eq(arg, "-F")) {
            if (has_f or i + 1 >= args.len) return error.InvalidArguments;
            has_f = true;
            i += 1;
            continue;
        }
        return error.InvalidArguments;
    }
    if (has_m and has_f) return error.InvalidArguments;
    if (!has_m and !has_f and !has_amend) return error.InvalidArguments;
}

fn validateRestore(args: []const []const u8) ParseError!void {
    const split = splitDashDash(args);
    const head_ops = try operands(split.head, &.{"--staged"}, &.{});
    const tail_len: usize = if (split.tail) |tail| tail.len else 0;
    if (head_ops + tail_len == 0) return error.InvalidArguments;
}

fn validateWorktree(args: []const []const u8) ParseError!void {
    if (args.len == 0) return error.InvalidArguments;
    if (eq(args[0], "list")) {
        if (try operands(args[1..], &.{ "--porcelain", "-z" }, &.{}) != 0) return error.InvalidArguments;
        if (!isOneOf("--porcelain", args[1..])) return error.InvalidArguments;
        return;
    }
    if (eq(args[0], "add")) {
        var has_detach = false;
        var has_b = false;
        var ops: usize = 0;
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (eq(arg, "--quiet") or eq(arg, "-q") or eq(arg, "--no-track") or eq(arg, "--track")) continue;
            if (eq(arg, "--detach")) {
                has_detach = true;
                continue;
            }
            if (eq(arg, "-b")) {
                if (has_b or i + 1 >= args.len or args[i + 1][0] == '-') return error.InvalidArguments;
                has_b = true;
                i += 1;
                continue;
            }
            if (arg[0] != '-') {
                ops += 1;
                continue;
            }
            return error.InvalidArguments;
        }
        if (has_detach and has_b) return error.InvalidArguments;
        if (ops != 1 and ops != 2) return error.InvalidArguments;
        return;
    }
    if (eq(args[0], "unlock")) {
        if (args.len != 2 or args[1][0] == '-') return error.InvalidArguments;
        return;
    }
    if (eq(args[0], "remove")) {
        if (try operands(args[1..], &.{ "--force", "-f" }, &.{}) != 1) return error.InvalidArguments;
        return;
    }
    if (eq(args[0], "prune")) {
        if (args.len != 1) return error.InvalidArguments;
        return;
    }
    return error.InvalidArguments;
}

fn validateMerge(args: []const []const u8) ParseError!void {
    if (args.len == 1 and eq(args[0], "--abort")) return;
    const split = splitDashDash(args);
    var mode_count: usize = 0;
    var has_m = false;
    var head_ops: usize = 0;
    var i: usize = 0;
    while (i < split.head.len) : (i += 1) {
        const arg = split.head[i];
        if (eq(arg, "--ff-only") or eq(arg, "--no-ff") or eq(arg, "--squash")) {
            mode_count += 1;
            continue;
        }
        if (eq(arg, "--no-verify")) continue;
        if (eq(arg, "-m")) {
            if (has_m or i + 1 >= split.head.len) return error.InvalidArguments;
            has_m = true;
            i += 1;
            continue;
        }
        if (arg[0] != '-') {
            head_ops += 1;
            continue;
        }
        return error.InvalidArguments;
    }
    if (mode_count > 1) return error.InvalidArguments;
    const tail_len: usize = if (split.tail) |tail| tail.len else 0;
    if (head_ops + tail_len != 1) return error.InvalidArguments;
}

fn validateLsRemote(args: []const []const u8) ParseError!void {
    const split = splitDashDash(args);
    const head_ops = try operands(split.head, &.{ "--heads", "--tags", "--symref" }, &.{});
    const tail_len: usize = if (split.tail) |tail| tail.len else 0;
    if (head_ops + tail_len == 0) return error.InvalidArguments;
}

fn validatePush(args: []const []const u8) ParseError!void {
    const split = splitDashDash(args);
    _ = try operands(split.head, &.{ "--set-upstream", "-u", "--dry-run" }, &.{});
}

fn validateConfig(args: []const []const u8) ParseError!void {
    if (args.len == 0) return error.InvalidArguments;
    const split = splitDashDash(args);
    if (isOneOf("--list", split.head) or isOneOf("-l", split.head)) {
        if (split.tail != null) return error.InvalidArguments;
        if (try operands(split.head, &.{ "--list", "-l", "--null", "-z", "--show-origin" }, &.{}) != 0) {
            return error.InvalidArguments;
        }
        return;
    }
    if (isOneOf("--get", split.head) or isOneOf("--get-all", split.head) or isOneOf("--get-regexp", split.head) or isOneOf("--type=bool", split.head)) {
        const head_ops = try operands(split.head, &.{ "--get", "--get-all", "--get-regexp", "--type=bool", "--null", "-z" }, &.{});
        const tail_len: usize = if (split.tail) |tail| tail.len else 0;
        if (head_ops + tail_len != 1) return error.InvalidArguments;
        return;
    }
    // Write forms: config [--add] [--] <key> <value>
    const head_ops = try operands(split.head, &.{"--add"}, &.{});
    const tail_len: usize = if (split.tail) |tail| tail.len else 0;
    if (head_ops + tail_len != 2) return error.InvalidArguments;
}

pub const ShowRefOptions = struct {
    args: []const []const u8,
    options_end: usize,
    name_count: usize = 0,
    verify: bool = false,
    quiet: bool = false,
    branches: bool = false,
    tags: bool = false,
    head: bool = false,
    dereference: bool = false,
    hash_only: bool = false,
    abbrev: usize = 40,
    exists: bool = false,
    exclude_existing: ?[]const u8 = null,

    pub fn nextName(self: ShowRefOptions, cursor: *usize) ?[]const u8 {
        while (cursor.* < self.args.len) {
            const index = cursor.*;
            cursor.* += 1;
            const arg = self.args[index];
            if (index > self.options_end or !std.mem.startsWith(u8, arg, "-")) return arg;
        }
        return null;
    }
};

pub fn parseShowRef(args: []const []const u8) ParseError!ShowRefOptions {
    var opts: ShowRefOptions = .{ .args = args, .options_end = args.len };
    for (args, 0..) |raw, index| {
        if (eq(raw, "--")) {
            opts.options_end = index;
            opts.name_count += args.len - index - 1;
            break;
        }
        if (!std.mem.startsWith(u8, raw, "-")) {
            opts.name_count += 1;
            continue;
        }
        const enabled = !std.mem.startsWith(u8, raw, "--no-");
        const flag = if (!enabled) raw[5..] else if (std.mem.startsWith(u8, raw, "--")) raw[2..] else raw;
        if (eq(flag, "verify")) {
            opts.verify = enabled;
        } else if (eq(flag, "quiet") or eq(raw, "-q")) {
            opts.quiet = enabled;
        } else if (eq(flag, "heads") or eq(flag, "branches")) {
            opts.branches = enabled;
        } else if (eq(flag, "tags")) {
            opts.tags = enabled;
        } else if (eq(flag, "head")) {
            opts.head = enabled;
        } else if (eq(flag, "dereference") or eq(raw, "-d")) {
            opts.dereference = enabled;
        } else if (eq(flag, "hash") or eq(raw, "-s")) {
            opts.hash_only = enabled;
            if (!enabled) opts.abbrev = 40;
        } else if (std.mem.startsWith(u8, raw, "--hash=")) {
            opts.hash_only = true;
            opts.abbrev = try showRefAbbrev(raw[7..]);
        } else if (eq(raw, "--abbrev")) {
            opts.abbrev = 7;
        } else if (eq(raw, "--no-abbrev")) {
            opts.abbrev = 40;
        } else if (std.mem.startsWith(u8, raw, "--abbrev=")) {
            opts.abbrev = try showRefAbbrev(raw[9..]);
        } else if (eq(flag, "exists")) {
            opts.exists = enabled;
        } else if (eq(raw, "--exclude-existing")) {
            opts.exclude_existing = "";
        } else if (std.mem.startsWith(u8, raw, "--exclude-existing=")) {
            opts.exclude_existing = raw[19..];
        } else {
            return error.InvalidArguments;
        }
    }
    if (opts.verify and opts.name_count == 0) return error.InvalidArguments;
    if (opts.exists and (opts.verify or opts.exclude_existing != null or opts.name_count != 1)) return error.InvalidArguments;
    if (opts.exclude_existing != null and (opts.verify or opts.name_count != 0)) return error.InvalidArguments;
    return opts;
}

fn showRefAbbrev(text: []const u8) ParseError!usize {
    const len = std.fmt.parseInt(usize, text, 10) catch return error.InvalidArguments;
    return if (len == 0) 40 else std.math.clamp(len, 4, 40);
}

fn validate(command: Command, args: []const []const u8) ParseError!void {
    switch (command) {
        .status => {
            const split = splitDashDash(args);
            const has_porcelain = isOneOf("--porcelain", split.head) or
                isOneOf("--porcelain=v1", split.head) or
                isOneOf("--porcelain=v2", split.head);
            const has_short = isOneOf("--short", split.head);
            if (!has_porcelain and !has_short) return error.InvalidArguments;
            const status_flags: []const []const u8 = &.{
                "--porcelain",
                "--porcelain=v1",
                "--porcelain=v2",
                "-b",
                "--ignored",
                "--short",
                "--branch",
                "-z",
                "--ahead-behind",
                "--no-ahead-behind",
                "--untracked-files=normal",
                "--untracked-files=all",
                "--untracked-files=no",
                "--ignore-submodules=none",
            };
            if (try operands(split.head, status_flags, &.{}) != 0) {
                return error.InvalidArguments;
            }
        },
        .branch => try validateBranch(args),
        .rev_parse => try validateRevParse(args),
        .fetch => try validateFetch(args),
        .describe => {
            if (try operands(args, &.{ "--tags", "--always", "--long", "--dirty" }, &.{"--abbrev="}) > 1) return error.InvalidArguments;
        },
        .rev_list => try validateRevList(args),
        .merge_base => {
            if (args.len == 4 and eq(args[0], "--is-ancestor") and eq(args[1], "--") and args[2].len > 0 and args[3].len > 0) return;
            if (args.len == 3 and eq(args[0], "--is-ancestor") and args[1][0] != '-' and args[2][0] != '-') return;
            if (args.len == 2 and args[0][0] != '-' and args[1][0] != '-') return;
            return error.InvalidArguments;
        },
        .reset => {
            const split = splitDashDash(args);
            if (split.tail) |tail| {
                if (tail.len > 0) {
                    const ops = try operands(split.head, &.{ "-q", "--quiet" }, &.{});
                    if (ops != 1) return error.InvalidArguments;
                    return;
                }
            }
            const valid_two = args.len == 2 and eq(args[0], "--hard") and args[1][0] != '-';
            const valid_three = args.len == 3 and eq(args[0], "--hard") and args[1][0] != '-' and eq(args[2], "--");
            if (!valid_two and !valid_three) return error.InvalidArguments;
        },
        .checkout => try validateCheckout(args),
        .clean => {
            const split = splitDashDash(args);
            if (split.tail) |tail| {
                if (tail.len > 0) {
                    if (try operands(split.head, &.{ "-fd", "-d", "-f", "-q", "--quiet" }, &.{}) != 0) return error.InvalidArguments;
                    if (!isOneOf("-fd", split.head) and !(isOneOf("-d", split.head) and isOneOf("-f", split.head))) return error.InvalidArguments;
                    return;
                }
            }
            if (args.len == 1 and eq(args[0], "-fd")) return;
            if (args.len != 2 or !eq(args[0], "-d") or !eq(args[1], "-f")) return error.InvalidArguments;
        },
        .fsck => {
            if (args.len != 1 or !eq(args[0], "--full")) return error.InvalidArguments;
        },
        .cat_file => {
            if (args.len == 1 and (eq(args[0], "--batch-check=%(objecttype)") or eq(args[0], "--batch-check=%(objectname)") or eq(args[0], "--batch"))) return;
            if (args.len != 2) return error.InvalidArguments;
            const is_exists = eq(args[0], "-e") and std.mem.endsWith(u8, args[1], "^{commit}");
            const is_type = eq(args[0], "-t") and args[1][0] != '-';
            const is_size = eq(args[0], "-s") and args[1][0] != '-';
            const is_pretty = eq(args[0], "-p") and args[1][0] != '-';
            if (!is_exists and !is_type and !is_size and !is_pretty) return error.InvalidArguments;
        },
        .remote => {
            if (args.len == 0) return;
            if (args.len == 1 and (eq(args[0], "-v") or eq(args[0], "--verbose"))) return;
            if (args.len == 2 and eq(args[0], "get-url") and args[1][0] != '-') return;
            if (args.len == 3 and eq(args[0], "get-url") and eq(args[1], "--push") and args[2][0] != '-') return;
            if (args.len != 3 or !eq(args[0], "set-url") or args[1][0] == '-') return error.InvalidArguments;
        },
        .pull => {
            if (args.len == 0) return;
            const n = try operands(args, &.{ "--progress", "--rebase" }, &.{});
            if ((n != 0 and n != 2) or !isOneOf("--progress", args)) return error.InvalidArguments;
        },
        .clone => {
            const split = splitDashDash(args);
            var head_ops: usize = 0;
            var i: usize = 0;
            while (i < split.head.len) : (i += 1) {
                const arg = split.head[i];
                if (eq(arg, "--no-checkout") or eq(arg, "--filter=blob:none") or eq(arg, "-q") or eq(arg, "--quiet")) continue;
                if (eq(arg, "--branch") or eq(arg, "-b")) {
                    if (i + 1 >= split.head.len or split.head[i + 1][0] == '-') return error.InvalidArguments;
                    i += 1;
                    continue;
                }
                if (arg[0] != '-') {
                    head_ops += 1;
                    continue;
                }
                return error.InvalidArguments;
            }
            const tail_len: usize = if (split.tail) |tail| tail.len else 0;
            if (head_ops + tail_len != 2) return error.InvalidArguments;
        },
        .log => try validateLog(args),
        .for_each_ref => {
            _ = try operands(args, &.{}, &.{ "--count=", "--sort=", "--contains=", "--merged=", "--format=" });
        },
        .config => try validateConfig(args),
        .diff => try validateDiff(args),
        .show => {
            const split = splitDashDash(args);
            const show_flags: []const []const u8 = &.{
                "--no-color",
                "--stat",
                "--patch",
                "--pretty=tformat:%h %ad %s",
                "--date=iso-strict",
                "--format=",
                "--diff-merges=first-parent",
                "--name-status",
                "-z",
                "-M",
                "--diff-filter=R",
                "--no-ext-diff",
                "--no-textconv",
                "--src-prefix=a/",
                "--dst-prefix=b/",
                "-w",
            };
            if (try operands(split.head, show_flags, &.{}) > 1) {
                return error.InvalidArguments;
            }
        },
        .blame => try validateBlame(args),
        .ls_files => {
            const split = splitDashDash(args);
            const ls_files_flags: []const []const u8 = &.{
                "--others",
                "-o",
                "--ignored",
                "-i",
                "--directory",
                "-u",
                "--exclude-standard",
                "-z",
            };
            if (split.tail != null) {
                if (try operands(split.head, ls_files_flags, &.{"--exclude-from="}) != 0) return error.InvalidArguments;
            } else {
                _ = try operands(split.head, ls_files_flags, &.{"--exclude-from="});
            }
        },
        .show_ref => _ = try parseShowRef(args),
        .tag => try validateTag(args),
        .ls_tree => {
            const split = splitDashDash(args);
            if (try operands(split.head, &.{ "-r", "--name-only", "-z" }, &.{}) != 1) {
                return error.InvalidArguments;
            }
        },
        .hash_object => {
            if (args.len == 1 and eq(args[0], "--stdin-paths")) return;
            if (try operands(args, &.{"-w"}, &.{}) != 1) {
                return error.InvalidArguments;
            }
        },
        .@"switch" => try validateSwitch(args),
        .merge => try validateMerge(args),
        .symbolic_ref => try validateSymbolicRef(args),
        .check_ref_format => {
            if (args.len == 1 and args[0][0] != '-') return;
            if (args.len == 2 and eq(args[0], "--branch") and args[1].len > 0) return;
            return error.InvalidArguments;
        },
        .update_ref => try validateUpdateRef(args),
        .write_tree => {
            if (args.len != 0) return error.InvalidArguments;
        },
        .read_tree => {
            if (args.len == 1 and eq(args[0], "--empty")) return;
            if (try operands(args, &.{ "-u", "--reset" }, &.{}) != 1) return error.InvalidArguments;
        },
        .add => try validateAdd(args),
        .commit => try validateCommit(args),
        .restore => try validateRestore(args),
        .worktree => try validateWorktree(args),
        .rebase => {
            if (args.len != 1 or !eq(args[0], "--abort")) return error.InvalidArguments;
        },
        .cherry_pick => {
            if (args.len != 1 or args[0][0] == '-') return error.InvalidArguments;
        },
        .ls_remote => try validateLsRemote(args),
        .push => try validatePush(args),
        .version => if (args.len != 0) return error.InvalidArguments,
        .check_ignore => {
            if (try operands(args, &.{ "--stdin", "-z", "-q", "--quiet" }, &.{}) != 0) return error.InvalidArguments;
            if (!isOneOf("--stdin", args)) return error.InvalidArguments;
        },
        .check_attr => {
            if (try operands(args, &.{ "--all", "-z", "--stdin" }, &.{}) != 0) return error.InvalidArguments;
            if (!isOneOf("--all", args) or !isOneOf("--stdin", args)) return error.InvalidArguments;
        },
        .init => {
            for (args) |arg| {
                if (eq(arg, "-q") or eq(arg, "--quiet") or std.mem.startsWith(u8, arg, "--template=")) continue;
                return error.InvalidArguments;
            }
        },
        .rm => {
            const split = splitDashDash(args);
            const head_ops = try operands(split.head, &.{ "--cached", "-r", "-q", "--quiet", "--ignore-unmatch", "-f", "--force" }, &.{});
            const tail_len: usize = if (split.tail) |tail| tail.len else 0;
            if (head_ops + tail_len == 0) return error.InvalidArguments;
        },
        .mv => {
            const split = splitDashDash(args);
            const head_ops = try operands(split.head, &.{ "-f", "--force", "-k" }, &.{});
            const tail_len: usize = if (split.tail) |tail| tail.len else 0;
            if (head_ops + tail_len != 2) return error.InvalidArguments;
        },
        .update_index => {
            if (try operands(args, &.{ "-z", "--index-info" }, &.{}) != 0) return error.InvalidArguments;
            if (!isOneOf("--index-info", args)) return error.InvalidArguments;
        },
        .stash => {
            if (args.len == 0) return error.InvalidArguments;
            if (eq(args[0], "list")) {
                if (try operands(args[1..], &.{}, &.{"--format="}) != 0) return error.InvalidArguments;
                return;
            }
            if (eq(args[0], "push")) {
                var i: usize = 1;
                while (i < args.len) : (i += 1) {
                    const arg = args[i];
                    if (eq(arg, "--include-untracked") or eq(arg, "-u") or eq(arg, "-q") or eq(arg, "--quiet")) continue;
                    if (eq(arg, "-m")) {
                        if (i + 1 >= args.len) return error.InvalidArguments;
                        i += 1;
                        continue;
                    }
                    return error.InvalidArguments;
                }
                return;
            }
            if (eq(args[0], "pop")) {
                if (try operands(args[1..], &.{ "-q", "--quiet" }, &.{}) > 1) return error.InvalidArguments;
                return;
            }
            return error.InvalidArguments;
        },
        .gc => {
            if (args.len != 1 or !eq(args[0], "--auto")) return error.InvalidArguments;
        },
        .submodule => {
            if (args.len == 0 or !eq(args[0], "update")) return error.InvalidArguments;
            if (try operands(args[1..], &.{ "--init", "--recursive", "-q", "--quiet" }, &.{}) != 0) return error.InvalidArguments;
        },
        .update, .upgrade => {
            if (try operands(args, &.{ "-c", "--check", "-f", "--force", "-h", "--help", "-V", "--version" }, &.{}) != 0) {
                return error.InvalidArguments;
            }
        },
        .help, .schema => {
            if (args.len != 0) return error.InvalidArguments;
        },
    }
}

test "help, schema, and commandToken for unimplemented commands" {
    try std.testing.expectEqual(Command.help, (try parse(&.{"--help"})).command);
    try std.testing.expectEqual(Command.help, (try parse(&.{"-h"})).command);
    try std.testing.expectEqual(Command.help, (try parse(&.{"help"})).command);
    try std.testing.expectEqual(Command.schema, (try parse(&.{"--schema"})).command);
    try std.testing.expectEqual(Command.schema, (try parse(&.{"schema"})).command);
    try std.testing.expectEqualStrings("bisect", commandToken(&.{ "-C", "/tmp", "--no-pager", "bisect", "start" }).?);
    try std.testing.expect(commandToken(&.{ "-C", "/tmp" }) == null);

    var help_out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer help_out.deinit();
    try writeHelp("0.6.9", &help_out.writer);
    try std.testing.expect(std.mem.find(u8, help_out.written(), "ugit --schema") != null);

    var schema_out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer schema_out.deinit();
    try writeSchema("0.6.9", &schema_out.writer);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, schema_out.written(), .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .object);
}

test "accept caller commands and reject unrelated Git commands" {
    const parsed = try parse(&.{ "-C", "/repo", "fetch", "origin", "--prune", "--progress" });
    try std.testing.expectEqual(Command.fetch, parsed.command);
    try std.testing.expectEqualStrings("/repo", parsed.directory);
    try std.testing.expect(parsed.quote_path);
    try std.testing.expectError(error.UnsupportedCommand, parse(&.{"archive"}));
    try std.testing.expectError(error.InvalidArguments, parse(&.{ "rebase", "main" }));
    try std.testing.expectError(error.InvalidArguments, parse(&.{ "tag", "-f", "v1" }));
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
    try std.testing.expectError(error.InvalidArguments, parse(&.{ "diff", "a", "b", "c" }));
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

test "gitflow commands and flags are validated" {
    try std.testing.expectEqual(Command.ls_tree, (try parse(&.{ "ls-tree", "HEAD" })).command);
    try std.testing.expectEqual(Command.hash_object, (try parse(&.{ "hash-object", "README.md" })).command);
    try std.testing.expectEqual(Command.@"switch", (try parse(&.{ "switch", "main" })).command);
    try std.testing.expectEqual(Command.merge, (try parse(&.{ "merge", "--ff-only", "origin/main" })).command);

    const valid: []const []const []const u8 = &.{
        &.{ "merge-base", "main", "feature" },
        &.{ "merge-base", "--is-ancestor", "main", "feature" },
        &.{ "rev-list", "--left-right", "--count", "main...feature" },
        &.{ "rev-list", "--count", "--left-right", "HEAD...origin/main" },
        &.{ "rev-list", "HEAD...origin/main", "--left-right", "--count" },
        &.{ "remote", "-v" },
        &.{ "remote", "--verbose" },
        &.{ "ls-tree", "HEAD" },
        &.{ "ls-tree", "-r", "HEAD" },
        &.{ "ls-tree", "--name-only", "HEAD" },
        &.{ "ls-tree", "-r", "--name-only", "HEAD" },
        &.{ "ls-tree", "--name-only", "-r", "HEAD" },
        &.{ "hash-object", "README.md" },
        &.{ "hash-object", "-w", "README.md" },
        &.{ "switch", "main" },
        &.{ "switch", "-c", "feature" },
        &.{ "switch", "-c", "feature", "main" },
        &.{ "log", "--stat", "-n", "5" },
        &.{ "log", "--oneline", "--stat", "--no-color", "-n", "5", "HEAD", "--", "src" },
        &.{ "log", "--name-only", "--max-count=10", "HEAD" },
        &.{ "log", "--name-status", "HEAD", "--", "src/cli.zig" },
        &.{ "branch", "-d", "feature" },
        &.{ "branch", "-D", "feature" },
        &.{ "branch", "-m", "new-name" },
        &.{ "branch", "-m", "old-name", "new-name" },
        &.{ "tag", "v1.0.0" },
        &.{ "tag", "v1.0.0", "HEAD~1" },
        &.{ "tag", "-a", "v1.0.0", "-m", "release 1.0.0" },
        &.{ "tag", "-a", "v1.0.0", "-m", "release 1.0.0", "HEAD~1" },
        &.{ "tag", "-m", "release 1.0.0", "-a", "v1.0.0" },
        &.{ "tag", "-m", "release 1.0.0", "-a", "v1.0.0", "HEAD~1" },
        &.{ "tag", "-d", "v1.0.0" },
        &.{ "merge", "--ff-only", "origin/main" },
        &.{ "ls-tree", "-z", "HEAD" },
    };
    for (valid) |args| _ = try parse(args);

    const invalid: []const []const []const u8 = &.{
        &.{ "merge-base", "main" },
        &.{ "merge-base", "-a", "main" },
        &.{ "merge-base", "--is-ancestor", "main" },
        &.{ "rev-list", "--left-right", "main...feature" },
        &.{ "rev-list", "--left-right", "--count", "main..feature" },
        &.{ "rev-list", "--left-right", "--count", "a...b", "c...d" },
        &.{ "remote", "-v", "origin" },
        &.{ "remote", "--verbose", "origin" },
        &.{"ls-tree"},
        &.{ "ls-tree", "-r" },
        &.{ "ls-tree", "HEAD", "src" },
        &.{"hash-object"},
        &.{ "hash-object", "-w" },
        &.{ "hash-object", "-w", "a", "b" },
        &.{ "hash-object", "--stdin", "a" },
        &.{"switch"},
        &.{ "switch", "-c" },
        &.{ "switch", "-c", "-bad" },
        &.{ "switch", "-c", "feature", "-bad" },
        &.{ "switch", "-c", "feature", "main", "extra" },
        &.{ "switch", "--detach", "-c", "feature" },
        &.{ "log", "--stat", "a", "b" },
        &.{ "log", "--stat", "-n" },
        &.{ "branch", "-d" },
        &.{ "branch", "-d", "-bad" },
        &.{ "branch", "-m" },
        &.{ "branch", "-m", "a", "b", "c" },
        &.{ "branch", "feature" },
        &.{ "tag", "-a", "v1" },
        &.{ "tag", "-m", "msg" },
        &.{ "tag", "-a", "v1", "-m" },
        &.{ "tag", "-a", "-m", "msg" },
        &.{ "tag", "-a", "v1", "-m", "msg", "HEAD", "extra" },
        &.{ "tag", "-d" },
        &.{ "tag", "-d", "v1", "v2" },
        &.{ "tag", "v1", "HEAD", "extra" },
        &.{"merge"},
        &.{ "merge", "--ff-only", "--no-ff", "main" },
        &.{ "merge", "--ff-only" },
        &.{ "merge", "--ff-only", "-bad" },
        &.{ "merge", "--ff-only", "a", "b" },
    };
    for (invalid) |args| try std.testing.expectError(error.InvalidArguments, parse(args));
}

test "gauntlet plumbing commands and flags are validated" {
    try std.testing.expectEqual(Command.symbolic_ref, (try parse(&.{ "symbolic-ref", "HEAD" })).command);
    try std.testing.expectEqual(Command.check_ref_format, (try parse(&.{ "check-ref-format", "--branch", "feature/x" })).command);
    try std.testing.expectEqual(Command.update_ref, (try parse(&.{ "update-ref", "refs/heads/main", "0123456789abcdef0123456789abcdef01234567" })).command);

    const valid: []const []const []const u8 = &.{
        &.{ "symbolic-ref", "HEAD" },
        &.{ "symbolic-ref", "-q", "HEAD" },
        &.{ "symbolic-ref", "--quiet", "refs/remotes/origin/HEAD" },
        &.{ "rev-parse", "--git-common-dir" },
        &.{ "rev-parse", "--verify", "HEAD" },
        &.{ "rev-parse", "--verify", "-q", "HEAD" },
        &.{ "rev-parse", "--verify", "--quiet", "HEAD" },
        &.{ "rev-parse", "-q", "--verify", "refs/heads/main" },
        &.{ "rev-parse", "--verify", "--end-of-options", "HEAD" },
        &.{ "rev-parse", "--verify", "--quiet", "--end-of-options", "-weird-ref" },
        &.{ "check-ref-format", "--branch", "main" },
        &.{ "check-ref-format", "--branch", "-bad" },
        &.{ "update-ref", "refs/heads/main", "1111111111111111111111111111111111111111" },
        &.{ "update-ref", "refs/heads/main", "1111111111111111111111111111111111111111", "0000000000000000000000000000000000000000" },
        &.{ "update-ref", "--no-deref", "HEAD", "1111111111111111111111111111111111111111" },
        &.{ "update-ref", "--no-deref", "refs/heads/main", "1111111111111111111111111111111111111111", "0000000000000000000000000000000000000000" },
        &.{ "update-ref", "-d", "refs/heads/old" },
        &.{ "update-ref", "-d", "refs/heads/old", "1111111111111111111111111111111111111111" },
        &.{ "update-ref", "--no-deref", "-d", "refs/heads/old" },
        &.{ "update-ref", "--no-deref", "-d", "refs/heads/old", "1111111111111111111111111111111111111111" },
        &.{ "diff", "--shortstat" },
        &.{ "diff", "--cached", "--shortstat", "HEAD" },
        &.{ "diff", "--quiet" },
        &.{ "diff", "--cached", "--quiet", "--", "src/cli.zig" },
        &.{ "diff", "--name-only", "-z", "HEAD~1..HEAD" },
        &.{ "diff", "--name-status", "-z", "--", "src" },
        &.{ "ls-files", "--others", "--exclude-standard" },
        &.{ "ls-files", "--others", "--exclude-standard", "-z" },
        &.{ "ls-files", "--others", "--exclude-standard", "-z", "--", "src" },
        &.{ "ls-files", "-z" },
        &.{ "symbolic-ref", "--short", "HEAD" },
        &.{ "check-ref-format", "refs/heads/main" },
    };
    for (valid) |args| _ = try parse(args);

    const invalid: []const []const []const u8 = &.{
        &.{"symbolic-ref"},
        &.{ "symbolic-ref", "-q" },
        &.{ "symbolic-ref", "HEAD", "refs/heads/main" },
        &.{ "rev-parse", "--verify" },
        &.{ "rev-parse", "--verify", "-q" },
        &.{ "rev-parse", "--verify", "--end-of-options" },
        &.{ "rev-parse", "--verify", "--end-of-options", "a", "b" },
        &.{ "rev-parse", "--verify", "a", "b" },
        &.{ "rev-parse", "--quiet", "--end-of-options", "HEAD" },
        &.{ "rev-parse", "--verify", "--bad", "HEAD" },
        &.{"check-ref-format"},
        &.{ "check-ref-format", "--branch" },
        &.{ "check-ref-format", "--branch", "a", "b" },
        &.{"update-ref"},
        &.{ "update-ref", "--no-deref" },
        &.{ "update-ref", "refs/heads/main" },
        &.{ "update-ref", "-d" },
        &.{ "update-ref", "-d", "a", "b", "c" },
        &.{ "update-ref", "a", "b", "c", "d" },
        &.{ "update-ref", "--stdin", "a", "b" },
        &.{ "ls-files", "--cached" },
        &.{ "ls-files", "a", "--", "b" },
    };
    for (invalid) |args| try std.testing.expectError(error.InvalidArguments, parse(args));
}

test "phases 1-5 gauntlet commands and flags are validated" {
    const valid: []const []const []const u8 = &.{
        &.{"write-tree"},
        &.{ "read-tree", "HEAD^{tree}" },
        &.{ "read-tree", "-u", "--reset", "HEAD^{tree}" },
        &.{ "add", "-A" },
        &.{ "add", "--", "a.txt", "b.txt" },
        &.{ "add", "-A", "--", "src" },
        &.{ "commit", "-m", "hello" },
        &.{ "commit", "--no-verify", "--quiet", "-F", "-" },
        &.{ "commit", "--amend" },
        &.{ "commit", "--amend", "-q", "-m", "reword" },
        &.{ "restore", "--staged", "--", "a.txt" },
        &.{ "restore", "a.txt", "b.txt" },
        &.{ "worktree", "list", "--porcelain" },
        &.{ "worktree", "add", "--quiet", "--detach", "/tmp/wt", "HEAD" },
        &.{ "worktree", "add", "-b", "feat", "/tmp/wt", "main" },
        &.{ "worktree", "add", "/tmp/wt" },
        &.{ "worktree", "unlock", "/tmp/wt" },
        &.{ "worktree", "remove", "--force", "/tmp/wt" },
        &.{ "worktree", "remove", "-f", "/tmp/wt" },
        &.{ "worktree", "prune" },
        &.{ "merge", "--abort" },
        &.{ "merge", "feature" },
        &.{ "merge", "--no-ff", "--no-verify", "-m", "merge msg", "--", "feature" },
        &.{ "merge", "--squash", "feature" },
        &.{ "rebase", "--abort" },
        &.{ "cherry-pick", "HEAD~1" },
        &.{ "ls-remote", "--heads", "origin" },
        &.{ "ls-remote", "--heads", "--tags", "--", "https://example.invalid/repo.git", "refs/heads/main" },
        &.{"push"},
        &.{ "push", "--dry-run", "origin", "main" },
        &.{ "push", "-u", "--", "origin", "HEAD:refs/heads/main" },
        &.{ "push", "--set-upstream", "origin", "main" },
        &.{ "cat-file", "--batch-check=%(objecttype)" },
        &.{ "log", "-1", "--format=%s", "--end-of-options", "HEAD", "--" },
        &.{ "log", "-1", "--format=%B", "HEAD" },
        &.{ "log", "--since=1700000000", "--format=%s" },
        &.{ "for-each-ref", "--format=%(refname)%09%(objectname)" },
        &.{ "for-each-ref", "--format=%(refname)%09%(objectname)", "refs/heads" },
        &.{ "branch", "--list", "--format=%(refname:short)" },
        &.{ "branch", "--list", "--format=%(refname:short)", "--", "main" },
        &.{ "branch", "-D", "--", "b1", "b2" },
        &.{ "branch", "-m", "--", "old", "new" },
        &.{ "diff", "--name-only", "-z", "--diff-filter=U" },
        &.{ "diff", "--name-only", "--no-renames", "-z", "--end-of-options", "HEAD~1", "HEAD", "--" },
        &.{ "reset", "--hard", "HEAD", "--" },
        &.{ "checkout", "--quiet", "--force", "--detach", "HEAD", "--" },
        &.{ "switch", "--quiet", "--detach", "--", "HEAD" },
        &.{ "switch", "-q", "main", "--" },
        &.{ "fetch", "--quiet", "--no-tags", "--", "origin", "main" },
    };
    for (valid) |args| _ = try parse(args);

    const invalid: []const []const []const u8 = &.{
        &.{ "write-tree", "extra" },
        &.{"read-tree"},
        &.{ "read-tree", "-u" },
        &.{"add"},
        &.{"commit"},
        &.{ "commit", "-m", "a", "-F", "-" },
        &.{ "commit", "-m" },
        &.{ "commit", "-F" },
        &.{"restore"},
        &.{ "restore", "--staged" },
        &.{"worktree"},
        &.{ "worktree", "list" },
        &.{ "worktree", "add", "--detach", "-b", "feat", "/tmp/wt" },
        &.{ "worktree", "unlock" },
        &.{ "worktree", "remove" },
        &.{ "worktree", "prune", "extra" },
        &.{"rebase"},
        &.{ "rebase", "--continue" },
        &.{"cherry-pick"},
        &.{ "cherry-pick", "a", "b" },
        &.{"ls-remote"},
        &.{ "ls-remote", "--heads" },
        &.{ "cat-file", "--batch-check=%(objectsize)" },
        &.{ "branch", "--format=%(refname:short)" },
        &.{ "reset", "--hard", "HEAD", "--", "extra" },
    };
    for (invalid) |args| try std.testing.expectError(error.InvalidArguments, parse(args));
}

test "paseo internal commands and flags are validated" {
    const valid: []const []const []const u8 = &.{
        &.{"--version"},
        &.{ "--no-optional-locks", "--literal-pathspecs", "-c", "core.fsmonitor=false", "-c", "safe.bareRepository=explicit", "-c", "diff.suppressBlankEmpty=false", "-c", "maintenance.auto=false", "-c", "gc.auto=0", "-c", "fetch.writeCommitGraph=false", "status", "--porcelain=v2", "--branch", "--ahead-behind", "--untracked-files=normal" },
        &.{ "status", "--porcelain=v2", "--branch", "--no-ahead-behind", "--untracked-files=all", "--ignore-submodules=none", "-z" },
        &.{ "status", "--porcelain=v1", "-z" },
        &.{ "config", "--null", "--list", "--show-origin" },
        &.{ "config", "--get-regexp", "^remote\\..+\\.url$" },
        &.{ "config", "--type=bool", "--get", "core.bare" },
        &.{ "config", "--add", "remote.origin.fetch", "+refs/heads/*:refs/remotes/origin/*" },
        &.{ "config", "branch.main.remote", "origin" },
        &.{ "rev-parse", "--absolute-git-dir", "--git-common-dir" },
        &.{ "rev-parse", "--path-format=absolute", "--git-path", "index" },
        &.{ "rev-parse", "--symbolic-full-name", "HEAD" },
        &.{ "rev-parse", "--verify", "--quiet", ":0:README.md" },
        &.{ "symbolic-ref", "--short", "HEAD" },
        &.{ "branch", "--show-current" },
        &.{ "branch", "--set-upstream-to=origin/main", "main" },
        &.{ "branch", "--track", "feat", "origin/main" },
        &.{ "for-each-ref", "--format=%(refname)%00%(symref)%00%(upstream)%00%(upstream:remoteref)%00%(objectname)%00%(upstream:track,nobracket)", "refs/heads/", "refs/remotes/" },
        &.{ "for-each-ref", "--sort=-committerdate", "--format=%(refname)%09%(committerdate:unix)%09%(objectname)", "refs/heads/" },
        &.{ "cat-file", "--batch" },
        &.{ "cat-file", "--batch-check=%(objectname)" },
        &.{ "hash-object", "--stdin-paths" },
        &.{ "rev-list", "HEAD", "--not", "--remotes" },
        &.{ "rev-list", "--parents", "--max-count=1", "--end-of-options", "HEAD" },
        &.{ "show-ref", "--verify", "--quiet", "refs/heads/main" },
        &.{ "merge-base", "--is-ancestor", "--", "HEAD~1", "HEAD" },
        &.{ "diff", "--no-ext-diff", "--no-textconv", "--src-prefix=a/", "--dst-prefix=b/", "-M", "-w", "--raw", "--no-abbrev", "-z", "HEAD" },
        &.{ "diff", "--numstat", "-z", "HEAD" },
        &.{ "diff", "--no-index", "--", "/dev/null", "untracked.txt" },
        &.{ "show", "--format=", "--diff-merges=first-parent", "--name-status", "-z", "-M", "--diff-filter=R", "HEAD" },
        &.{ "log", "HEAD", "--max-count=10", "--root", "--diff-merges=first-parent", "--no-show-signature", "--no-relative", "-z", "--format=%x1e%H%x00%h%x00%an%x00%aI%x00%s", "--raw", "--numstat", "-M" },
        &.{ "ls-files", "-o", "-i", "--directory", "--exclude-standard", "-z" },
        &.{ "ls-files", "-u" },
        &.{ "ls-files", "-z", "--", ":(literal)src/main.zig" },
        &.{ "ls-tree", "-r", "-z", "HEAD", "--", ":(literal)src/main.zig" },
        &.{ "-c", "core.excludesFile=/tmp/ex", "-c", "core.ignoreCase=true", "check-ignore", "--stdin", "-z" },
        &.{ "check-attr", "--all", "-z", "--stdin" },
        &.{ "init", "-q", "--template=" },
        &.{ "rm", "--cached", "-r", "-q", "--ignore-unmatch", "--", "a.txt" },
        &.{ "mv", "--", "old.txt", "new.txt" },
        &.{ "update-index", "-z", "--index-info" },
        &.{ "read-tree", "--empty" },
        &.{ "reset", "-q", "HEAD", "--", "a.txt" },
        &.{ "checkout", "-q", "--", "a.txt" },
        &.{ "checkout", "-b", "feat", "--track", "origin/main" },
        &.{ "checkout", "-b", "feat", "--no-track", "origin/main" },
        &.{ "clean", "-fd", "-q", "--", "untracked.txt" },
        &.{ "update-ref", "--stdin", "-z", "-m", "paseo" },
        &.{ "worktree", "list", "--porcelain", "-z" },
        &.{ "worktree", "add", "/tmp/wt", "-b", "feat", "--no-track", "main" },
        &.{ "worktree", "remove", "/tmp/wt", "--force" },
        &.{"pull"},
        &.{ "fetch", "--dry-run", "--porcelain", "--no-recurse-submodules", "--force", "origin", "+refs/heads/main:refs/remotes/origin/main" },
        &.{ "clone", "--no-checkout", "--filter=blob:none", "--", "https://example.invalid/repo.git", "dir" },
        &.{ "clone", "https://example.invalid/repo.git", "dir" },
        &.{ "ls-remote", "--symref", "--", "https://example.invalid/repo.git", "HEAD" },
        &.{ "stash", "list", "--format=%gd%x00%s" },
        &.{ "stash", "push", "--include-untracked", "-m", "paseo" },
        &.{ "stash", "pop", "stash@{0}" },
        &.{ "submodule", "update", "--init", "--recursive" },
    };
    for (valid) |args| _ = try parse(args);
}
