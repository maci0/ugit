# ugit Feature Support Matrix

`ugit` implements a fast, static, pure-Zig **subset of Git** (54 commands: 50
Git subcommands plus `help`, `schema`, `update`, `upgrade`; zero libc, zero Git
subprocesses, zero libgit2) designed for embedded updaters, coding agents,
CI/automation harnesses, and high-throughput read/write repository workflows.

Legend:
- **✅ Supported** — implemented in pure Zig with byte-for-byte Git conformance tests.
- **⚠️ Partial** — core forms implemented; specific flags, protocols, or edge cases intentionally omitted (see rationale).
- **❌ Not Supported** — intentionally excluded (see rationale).

Exact accepted flags and input bounds are specified in [CONTRACT.md](CONTRACT.md). Unimplemented Git subcommands exit `128` with an error pointing to `ugit --help` and `ugit --schema`.

---

## 1. Inspection & History

| Feature / Command | Status | Scope & Notes | Why In / Why Not |
| --- | :---: | --- | --- |
| `status` | ✅ | `--porcelain[=v1\|v2]`, `-b`, `-z`, `--short`, `--ignored`, `--ahead-behind`, `--no-ahead-behind`, `--untracked-files=normal\|all\|no`, `--ignore-submodules=none`, pathspecs | Core working-tree inspection for updaters, agents, and IDE/CLI tooling; stat-cached parallel walk. |
| `diff` | ✅ | Working tree, `--cached`/`--staged`, rev/range, `--name-only`, `--name-status`, `--stat`, `--shortstat`, `--numstat`, `--raw --no-abbrev`, `-z`, `-w`, `-M`, `--diff-filter=U\|R\|RC`, `--no-index`, pathspecs | Essential for code review, agent patch generation, and change detection; uses Myers diff + SIMD tree prefix skip. |
| `log` | ✅ | `--oneline`, `-n` / `--max-count=`, `--format=`, `--since=`, `--root`, `--diff-merges=first-parent`, `--raw`, `--numstat`, `--name-only`, `--name-status`, `-M`, `-z`, ranges, pathspecs | Core history inspection; accelerated by `commit-graph` `u32` `logFast` walker, zero-alloc prefix inflation, and `TreeByteCache`. |
| `show` | ✅ | Commits (`--stat`, `--patch`, `--name-status`, `--format=`, `-z`), trees, blobs (`<rev>:<path>`, `<rev>:./<path>`) | Needed to inspect commits, patches, and file contents at historical revisions without checkout. |
| `blame` | ✅ | `-L <start>,<end>`, `-- <file>` | Frequently used by coding agents to trace line origins and recent changes. |
| `describe` | ✅ | `--always`, `--tags`, `--long`, `--dirty`, `--abbrev=<n>` | Primary version-discovery command for Moonraker/Phobos updaters and release scripts. |
| `ls-files` | ✅ | Tracked index, `-o` (others), `-i` (ignored), `--exclude-standard`, `--exclude-from=`, `--directory`, `-u` (unmerged), `-z`, pathspecs | Fast index enumeration and untracked/ignored file discovery for tooling and agents. |
| `ls-tree` | ✅ | `-r`, `--name-only`, `-z`, `<tree-ish> [-- <pathspecs...>]` | Fast tree listing without checkout; parallelized with 2-level subtree work-stealing. |
| `rev-list` | ✅ | `--count`, `--left-right`, `--max-count=`, `--parents`, `--tags`, `--not --remotes`, ranges (`A..B`, `A...B`) | Ahead/behind counts and DAG traversal used by updaters, agents, and branch-status UIs. |
| `merge-base` | ✅ | LCA of commits, `--is-ancestor`, `--` | Fast-forward checks and divergence detection; uses generation-ordered `commit-graph` fast path and first-parent spine probe. |
| `grep` | ❌ | Not implemented | General regex/search engines (`rg`, `grep`) already outperform and out-feature `git grep` without bloating a static Git binary. |
| `bisect` | ❌ | Not implemented | Interactive/stateful debugging workflow outside automated updater and coding-agent hot paths; easy to script over `rev-list` + `checkout`. |
| `shortlog` / `whatchanged` / `reflog` | ❌ | `reflog` writes are maintained on ref updates, but `git reflog` viewer and `shortlog` are omitted | Low-frequency human summary commands; `log --format=` covers programmatic history queries. |

---

## 2. Working Tree & Staging

| Feature / Command | Status | Scope & Notes | Why In / Why Not |
| --- | :---: | --- | --- |
| `init` | ✅ | `-q`, `--template=<dir>` (no `--bare`, `-b`) | Needed to create fresh local repositories in tests, harnesses, and agents. |
| `add` | ✅ | Paths, `-A`, `.gitignore` enforcement, preserves tracked submodule gitlinks | Core staging command for local commits. |
| `commit` | ✅ | `-m`, `-F`, `--amend`, `-q` | Core commit creation for agents and gitflow/gauntlet workflows. |
| `reset` | ✅ | `--hard <rev>`, `<rev> -- <paths...>`, `-q` | Recovery, unstaging, and branch-pointer rollback for updaters and agents. |
| `restore` | ✅ | `--staged`, `-- <paths...>` | Modern porcelain equivalent for discarding worktree edits or unstaging files. |
| `checkout` | ✅ | Branches, detached `HEAD`, `-b <branch> [--track\|--no-track] <start>`, `-f`, `-q`, `-- <paths...>` | Core branch switching, recovery, and file restoration. |
| `switch` | ✅ | `<branch>`, `-c <new> [<start>]`, `--detach` | Modern branch-switching porcelain used by coding agents and developers. |
| `clean` | ✅ | `-fd [-q] [-- <paths...>]`; preserves nested Git repos and respects `.gitignore` | Required for updater recovery and workspace cleanup without deleting nested repos. |
| `rm` | ✅ | `--cached`, `-r`, `-f`, `-q`, `--ignore-unmatch` | Needed for index/worktree file removal in staging workflows. |
| `mv` | ✅ | File rename/move updating index and worktree atomically (with `FICLONE` reflink copy fallback on cross-device moves) | Needed for clean file moves in agent and tooling workflows. |
| `stash` | ⚠️ | `list`, `push [-m <msg>] [-u]`, `pop` (no `apply`, `drop`, `-p`, or branch creation) | Covers temporary worktree save/restore in agents and IDE tooling without interactive TTY complexity. |
| Interactive staging (`add -p`, `add -i`, `checkout -p`) | ❌ | Not implemented | Requires an interactive terminal/hunk-editing UI; out of scope for headless updaters and agents. |

---

## 3. Branching, Tags & Merging

| Feature / Command | Status | Scope & Notes | Why In / Why Not |
| --- | :---: | --- | --- |
| `branch` | ✅ | List (`-a`, `-r`, `--format=%(refname:short)`), `--show-current`, `--set-upstream-to=`, `--track`, `-d` / `-D`, `-m` | Core branch management across updaters, gitflow, and agents. |
| `tag` | ✅ | List, lightweight & annotated (`-a -m`), `-d` | Needed for release tagging, gitflow, and version queries. |
| `merge` | ⚠️ | Fast-forward, `--ff-only`, `--no-ff`, `--squash`, 3-way line merge with conflict markers & stages 1–3, `--abort` (no octopus >2 parents or custom merge drivers) | Covers standard branch integration and conflict recording while keeping merge logic bounded and pure Zig. |
| `rebase` | ⚠️ | Only as `pull --rebase`, which replays linear commits; `rebase --abort` | Covers non-interactive branch rebasing in agent/gauntlet workflows without spawning `$EDITOR`. |
| `cherry-pick` | ⚠️ | Single commits (no `--no-commit`, `--abort`, or ranges) | Covers targeted commit backports in gitflow and agent workflows. |
| `revert` | ❌ | Not implemented | Rarely used by updaters/agents; can be achieved via `diff` / `checkout` / `commit` if needed. |
| `rerere` | ❌ | Not implemented | Stateful conflict-resolution cache for long-lived human conflict workflows; unnecessary complexity for automated callers. |

---

## 4. Remotes & Network Transport

| Feature / Command | Status | Scope & Notes | Why In / Why Not |
| --- | :---: | --- | --- |
| `remote` | ✅ | `get-url`, `set-url`, `-v` (no `add`, `remove`, `rename`) | Core remote configuration management. |
| `fetch` | ✅ | Smart HTTP(S) v1/v2, `--prune`, `--dry-run`, `--porcelain`, `--force`, `--no-recurse-submodules`, refspecs | Core updater and agent sync primitive; pure-Zig TLS/HTTP without curl or subprocesses. |
| `pull` | ✅ | 0-arg and `[--rebase] <remote> <commit>` | Core update command for Moonraker/Phobos and developers. |
| `push` | ✅ | Smart HTTP(S) `git-receive-pack`, `-u` / `--set-upstream`, `--dry-run`, refspecs (no `--force`, `--delete`, `--tags`) | Required by coding agents (`microagent`, `paseo`) and release workflows to publish branches/tags. |
| `clone` | ✅ | Smart HTTP(S), `--branch`, `--no-checkout`, `--filter=blob:none` | Needed to bootstrap repositories, including partial blobless clones. |
| `ls-remote` | ✅ | `--heads`, `--tags`, `--symref`, ref patterns | Fast remote ref discovery without downloading packs. |
| Smart HTTP / HTTPS (TLS) | ✅ | Native Zig `std.http` + `std.crypto.tls` with certificate verification | Satisfies zero-libc, zero-curl, zero-subprocess constraint on both x86-64 and ARMv7. |
| SSH transport (`ssh://`, `git@...`) | ❌ | Not implemented | Requires spawning an external `ssh` binary or bundling an entire SSH implementation, violating the zero-subprocess / small-binary goal. |
| `git://` daemon / dumb HTTP | ❌ | Not implemented | Legacy unauthenticated/unencrypted protocols superseded by Smart HTTPS. |
| Credential helpers (`credential.*`) | ❌ | Not implemented | Spawns external helper processes; violates the zero-subprocess security boundary. |

---

## 5. Worktrees & Submodules

| Feature / Command | Status | Scope & Notes | Why In / Why Not |
| --- | :---: | --- | --- |
| `worktree` | ✅ | `list --porcelain [-z]`, `add [-b\|--detach\|--no-track]` (reflink-clones unchanged verified regular files from the source worktree via `FICLONE` when supported), `unlock`, `remove`, `prune` | Heavily used by coding agents (`gauntlet`, `paseo`) to isolate concurrent branches without full clones. |
| `submodule` | ⚠️ | `update --init [--recursive]` (no `add`, `sync`, `foreach`, `deinit`) | Covers checking out pinned submodules during repo setup; full submodule lifecycle scripts are shell-heavy and out of scope. |

---

## 6. Plumbing, Config & Maintenance

| Feature / Command | Status | Scope & Notes | Why In / Why Not |
| --- | :---: | --- | --- |
| `rev-parse` | ✅ | `--verify`, `--short`, `--abbrev-ref`, `--symbolic-full-name`, `--is-inside-work-tree`, `--show-toplevel`, `--git-dir`, `--absolute-git-dir`, `--git-common-dir`, `--git-path`, `--path-format=absolute`, `:0:<path>`, multi-flag queries | Universal plumbing command used by virtually every Git caller. |
| `for-each-ref` | ✅ | Multiple prefixes, `--sort=`, `--format=` (including `%(refname)`, `%(objectname)`, `%(symref)`, `%(upstream)`, `%(upstream:track,nobracket)`, `%(push)`, `%(worktreepath)`, `%(committerdate:unix)`), peeled `^<oid>` tags | Zero-inflate / prefix-inflate metadata listing for branches, tags, and worktree/upstream status. |
| `show-ref` | ✅ | `--heads`, `--tags`, `--verify [-q]` | Fast ref enumeration and existence checks. |
| `symbolic-ref` | ✅ | Read, `-q`, `--short` | Branch-pointer inspection and unborn-branch management. |
| `update-ref` | ✅ | Single update, `-d`, `--stdin [-z]` transactional batch | Atomic ref updates for plumbing callers (`gauntlet`, `paseo`). |
| `check-ref-format` | ✅ | Standard Git refname validation rules | Validates branch/tag names before ref writes. |
| `cat-file` | ✅ | `-t`, `-s`, `-e`, `-p`, `--batch`, `--batch-check=%(objectname)`, `--batch-check=%(objecttype)` | Direct object-database inspection with zero-inflate `-t`/`-e` fast paths. |
| `hash-object` | ✅ | `-w <file>`, `--stdin-paths` | Direct loose object hashing and writing. |
| `write-tree` / `read-tree` / `update-index` | ✅ | `write-tree`, `read-tree [--empty \| -u --reset]`, `update-index -z --index-info` | Core index/tree plumbing for programmatic commits and snapshots. |
| `check-ignore` / `check-attr` | ✅ | `--stdin -z`, `--all` | Programmatic `.gitignore` and `.gitattributes` queries for tools and agents. |
| `config` | ✅ | `--get`, `--get-all`, `--get-regexp`, `--type=bool`, `--list` (`-z`, `--show-origin`), `--add`, `<key> <value>`, `-c key=val` | Local/global config reads and writes needed by all callers. |
| `fsck` | ✅ | `--full` pack/index SHA-1 checksum verification and object graph integrity | Required by updaters for corruption detection and recovery. |
| `--version` / `version` | ✅ | Prints `git version 2.47.0 (ugit 0.6.10)` | Compatibility banner for callers probing Git availability. |
| `--help` / `-h` / `help` | ✅ | Prints usage, global options, and the full list of implemented commands (works outside a repo) | Self-documenting CLI discovery; unimplemented subcommands point here. |
| `--schema` / `schema` | ✅ | Prints machine-readable JSON schema of global options and all implemented commands (works outside a repo) | Enables coding agents and harnesses to introspect supported commands programmatically. |
| `update` / `upgrade` | ✅ | `-c`/`--check`, `-f`/`--force`, `-h`/`--help`, `-V`/`--version`; optional `GITHUB_TOKEN` | Pure-Zig self-updater: checks GitHub Releases, verifies `.sha256` sidecar, extracts `bin/ugit` in memory, and atomically replaces the running executable. |
| `gc` / `repack` / `prune` / `pack-objects` | ❌ | Not implemented (`buildPack` exists internally for `push` only) | Background repository repacking is an optimization maintenance task; keeping `ugit` free of multi-GB repack engines preserves small binary size and bounded RAM. |
| `archive` / `bundle` / `fast-export` / `notes` | ❌ | Not implemented | Specialized interchange/annotation formats rarely used by updaters or coding agents. |

---

## 7. Repository Formats, Security & Platform Boundaries

| Capability | Status | Details | Why In / Why Not |
| --- | :---: | --- | --- |
| SHA-1 object format (`pack` v2/v3, `.idx` v2, `index` v2/v3, `commit-graph` v1/split) | ✅ | Full read/write support with bounded memory and explicit overflow checks | Covers virtually all existing public Git repositories, including Top 10 monorepos (`chromium`, `linux`, `llvm`, etc.). |
| Copy-on-write reflink copies (Linux `FICLONE`) | ✅ | Always attempts `FICLONE` (`0x40049409`) first for file copies, `worktree add`, and cross-device `mv`, with bounded 64 KiB streaming fallback; never follows symlinks | Zero-block O(1) copies on Btrfs/XFS/bcachefs while remaining portable across ext4, tmpfs, and ARMv7 kernels. |
| Shallow repositories | ⚠️ | Reads, fetches into and checks repositories that Git cloned with `--depth`; cannot create or deepen one | Updates must also work in a repository that was cloned with little history. |
| Sparse checkouts | ⚠️ | Keeps excluded files out of the worktree (cone and non-cone patterns); no `sparse-checkout` command, no sparse index | Needed so that an update does not bring excluded files back. |
| SHA-256 object format | ❌ | Rejected explicitly | Very low adoption; doubling OID sizes/types across every hot path would inflate binary size and memory footprint. |
| Hooks execution (`.git/hooks/*`) | ❌ | Never executed | Intentional security boundary: `ugit` never spawns external processes or runs untrusted repo scripts. |
| External filters (`clean`/`smudge`, Git LFS) & diff/merge drivers | ❌ | Never executed | Same zero-subprocess security boundary; prevents arbitrary code execution from `.gitattributes`/`.git/config`. |
| GPG / SSH commit & tag signing (`-S`, `--verify-signature`) | ❌ | Not implemented (`--no-show-signature` accepted) | Requires external `gpg`/`ssh-keygen` subprocesses or heavy crypto toolchains. |
| Symlink-safe worktree mutations & `.git` path hardening | ✅ | Never follows worktree symlinks during writes; rejects `.git`/traversal paths | Mandatory safety guarantee against malicious trees and network-supplied paths. |
| CRLF / `core.autocrlf` / `ident` text conversions | ❌ | Raw byte-preserving LF/as-is behavior | Avoids hidden content rewriting and keeps index/worktree hashing fast and predictable on Linux targets. |
