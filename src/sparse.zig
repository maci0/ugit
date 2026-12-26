// SPDX-License-Identifier: GPL-3.0-only
//! Sparse checkout: which tracked paths stay out of the worktree.
const std = @import("std");
const Repo = @import("Repo.zig");
const config = @import("config.zig");
const ignore = @import("ignore.zig");
const worktree = @import("worktree.zig");

fn readOptional(repo: Repo, dir: std.Io.Dir, name: []const u8) !?[]u8 {
    return dir.readFileAlloc(repo.io, name, repo.allocator, .limited(Repo.max_file_bytes)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
}

/// Reads `core.sparseCheckout`. `git sparse-checkout` stores it in `config.worktree`.
fn enabled(repo: Repo) !bool {
    const shared = try readOptional(repo, repo.common, "config") orelse return false;
    defer repo.allocator.free(shared);
    const shared_value = config.isTrue(config.value(shared, "core", "sparsecheckout"));
    if (!config.isTrue(config.value(shared, "extensions", "worktreeconfig"))) return shared_value;
    const own = try readOptional(repo, repo.git, "config.worktree") orelse return shared_value;
    defer repo.allocator.free(own);
    const own_value = config.value(own, "core", "sparsecheckout") orelse return shared_value;
    return config.isTrue(own_value);
}

/// Returns null when sparse checkout is off or has no pattern file, as Git does.
fn loadPatterns(repo: Repo) !?ignore.SparsePatterns {
    if (!try enabled(repo)) return null;
    const bytes = try readOptional(repo, repo.git, "info/sparse-checkout") orelse return null;
    errdefer repo.allocator.free(bytes);
    return try ignore.SparsePatterns.init(repo.allocator, bytes);
}

/// Clears skip-worktree on paths that exist although the sparse checkout excludes them, as Git does
/// when it reads an index. Without sparse checkout the flag was set by hand and stays.
pub fn clearPresent(repo: Repo, entries: []worktree.Entry) !void {
    for (entries) |entry| {
        if (entry.skipWorktree()) break;
    } else return;
    if (!try enabled(repo)) return;
    var dir_cache = worktree.DirCache.init(repo);
    defer dir_cache.deinit();
    for (entries) |*entry| {
        if (!entry.skipWorktree()) continue;
        const p = dir_cache.resolveParent(entry.path) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.SymLinkLoop => continue,
            else => return err,
        };
        if (try worktree.statFastInDir(repo.io, p.dir, p.name) == null) continue;
        entry.setSkipWorktree(false);
    }
}

/// Gives `target` what the index entries in `old` know about the same paths (stat data of unchanged content
/// and flags), then applies the sparse patterns. Both slices are sorted by path. Returns true when the patterns decided the skip-worktree flags.
pub fn carryOver(repo: Repo, target: []worktree.Entry, old: []const worktree.Entry) !bool {
    var oi: usize = 0;
    for (target) |*entry| {
        while (oi < old.len and std.mem.order(u8, old[oi].path, entry.path) == .lt) oi += 1;
        if (oi == old.len) break;
        const prev = old[oi];
        if (entry.stage != 0 or prev.stage != 0 or !std.mem.eql(u8, prev.path, entry.path)) continue;
        entry.setSkipWorktree(prev.skipWorktree());
        if (!prev.sameContent(entry.*)) continue;
        entry.assume_valid = prev.assume_valid;
        entry.copyStat(prev);
    }
    var patterns = try loadPatterns(repo) orelse return false;
    defer patterns.deinit(repo.allocator);
    for (target) |*entry| {
        if (entry.stage != 0) continue;
        entry.setSkipWorktree(!try patterns.includes(entry.path));
    }
    return true;
}
