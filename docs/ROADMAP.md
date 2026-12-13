# ugit Roadmap

This document tracks the Git command surface for full
[`maci0/gauntlet`](https://github.com/maci0/gauntlet) orchestration and
full-write GitFlow workflows beyond the Moonraker/Phobos updater,
[`maci0/microagent`](https://github.com/maci0/microagent) read-only `git` tool,
and lightweight GitFlow/plumbing surface documented in [CONTRACT.md](CONTRACT.md).

**Status:** Phases 1–5 are implemented and wired into `ugit` (41 command families),
preserving `ugit`'s core invariants: pure Zig 0.17, zero libc, zero runtime
recursion, explicit bounds and overflow checks, clean `misra_lint`,
byte-for-byte Git-oracle conformance, and a small static ARMv7 Cortex-A7
(`arm-linux-musleabihf`) footprint.

---

## Phase 1 — Local Staging, Committing & Snapshot Plumbing (Implemented)

Implemented in `src/stage.zig` and wired in `src/cli.zig` / `src/commands.zig`:

- **`write-tree`** — serialize the current `.git/index` into canonical Git tree objects via `Repo.storeObject` and print the root tree OID.
- **`read-tree [-u --reset] <tree>`** — replace the index (and optionally worktree with `-u --reset`) from a tree OID; pairs with `write-tree` for fast attempt snapshots and rollbacks.
- **`add [-A] <paths...>`** — hash working-tree files into loose blobs and update `.git/index` entries (including deletions and executable/symlink modes).
- **`commit [--no-verify] [--quiet|-q] [-m <msg>] [--amend] [-F <path|->]`** — build root tree from index, create commit object (reading `user.name`/`user.email`), update current branch ref and `logs/HEAD`.
- **`restore [--staged] <paths...>`** — unstage index entries from `HEAD` or restore worktree files from index.

## Phase 2 — Linked Worktree Lifecycle (Implemented)

Implemented in `src/worktrees.zig` and wired in `src/cli.zig` / `src/commands.zig`:

- **`worktree list --porcelain`** — enumerate main and `.git/worktrees/*` entries (`worktree`, `HEAD`, `branch`/`detached`, `locked`).
- **`worktree add [--quiet|-q] [--detach | -b <branch>] <dir> [<base>]`** — create linked worktree metadata under `.git/worktrees/<id>/` (`HEAD`, `gitdir`, `commondir`) and check out `<base>`.
- **`worktree unlock <dir>`** — remove `.git/worktrees/<id>/locked`.
- **`worktree remove [--force|-f] <dir>`** — delete linked worktree directory and metadata safely (without following symlinks).
- **`worktree prune`** — remove stale `.git/worktrees/*` entries whose worktree paths no longer exist.

## Phase 3 — 3-Way Merge, Rebase & Conflict Handling (Implemented)

Implemented in `src/worktree.zig` and `src/merge.zig` and wired in `src/cli.zig` / `src/commands.zig`:

- **Multi-stage index (stages 1/2/3)** — parse and write unmerged index entries (`base`, `ours`, `theirs`) in `src/worktree.zig`.
- **Bounded 3-way line merge engine** — iterative 3-way merge on top of `src/diff.zig`'s Myers line diff, emitting standard `<<<<<<<` / `=======` / `>>>>>>>` conflict markers.
- **`merge [--ff-only | --squash | --no-ff] [--no-verify] [-m <msg>] [--] <ref>` & `merge --abort`** — perform 3-way merge, write `MERGE_HEAD`/`MERGE_MSG`, and cleanly abort/restore on `--abort`.
- **`diff --name-only [-z] --diff-filter=U`** — list unmerged/conflicted paths from index stages 1–3.
- **`rebase --abort` & `pull --rebase`** — replay linear local commits onto upstream or abort an in-progress rebase.
- **`cherry-pick <commit>`** — apply a single commit's diff onto `HEAD` via the 3-way merge engine.

## Phase 4 — Remote Discovery & Push Transport (Implemented)

Implemented in `src/transport.zig` and wired in `src/cli.zig` / `src/commands.zig`:

- **`ls-remote [--heads] [--tags] [--] <remote-or-url> [<refs...>]`** — reuse `transport.zig` smart-HTTP `/info/refs?service=git-upload-pack` advertisement to list remote refs without fetching a pack.
- **`push [--set-upstream|-u] [--dry-run] [--] [<remote>] [<refspec>...]`**:
  - Smart-HTTP `git-receive-pack` protocol (`/info/refs?service=git-receive-pack` + `POST /git-receive-pack`).
  - Bounded packfile v2 writer (objects reachable from pushed tip minus remote-advertised wants, compressed with zlib).

## Phase 5 — Additional `gauntlet` Query Formats & Batching (Implemented)

Implemented in `src/commands.zig` and `src/display.zig`:

- **`cat-file --batch-check=%(objecttype)`** — stream newline-delimited revisions from `stdin` and print object types (or `<rev> missing`).
- **`log` extensions** — `--since=<unix-seconds>`, `--format=%s`, `--format=%B`, `-1`, `--end-of-options`.
- **`for-each-ref --format=%(refname)%09%(objectname) [<prefix>]`** — tab-separated ref + OID format for fast branch/ref enumeration.
- **`branch --list --format=%(refname:short) [-- <pattern>]`** — pattern-filtered short branch names, plus `--` and multi-branch `-d`/`-D`.
- **`diff --no-renames --end-of-options <from> <to>`** — explicit `--end-of-options` separator and two-rev positional form.
