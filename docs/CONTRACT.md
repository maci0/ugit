# Updater Command Contract

[CLI and updates](#cli-and-updates) · [Maintenance](#maintenance) · [Status and history](#status-and-history) · [References](#references) · [Objects and index](#objects-and-index) · [Configuration](#configuration) · [Branches and tags](#branches-and-tags) · [Working tree and commits](#working-tree-and-commits) · [Remotes and transfer](#remotes-and-transfer) · [Limits](#formats-safety--bounds)

## Source pins

Scope (runtime Git calls incl. version discovery & Feather recovery, excl. fixtures; not a general replacement for Git):
- Forge-X 1.4.2 (read 2026-10-31): `/opt/config/mod/.root/moonraker/components/update_manager/git_deploy.py` (SHA-256 `73361916310ad82335e3b39814822be3827cd733f242a1f79cff27af74d224aa`), `moonraker/utils/__init__.py` (SHA-256 `f9252faa005cfb31993d48c2ef87a2f31422e9944a079d759e8a82ff1e566c3b`).
- Phobos commit `6d2a94283ce257abc744b22b4312515f08176f8e`: `src/components/update_manager.zig` (SHA-256 `899c980443063e0c8afc89a8eb8ffba526ce1fe6e5c05da5013ed9c269b0ec10`), `src/components/feather_updates.zig` (SHA-256 `38dae9a5c08cc63e7ba01015504033cea30cb7bdd41240f878ae8e39816cbd45`).
- `getpaseo/paseo` commit `c8c62e4` (`packages/`, `plugins/`).

## Global options and environment

Globals (repeatable): `-C <dir>`, `--no-pager`, `--no-optional-locks`, `--literal-pathspecs`, `-c <k>=<v>` (`core.quotePath`, `core.fsmonitor`, `safe.bareRepository`, `diff.suppressBlankEmpty`, `maintenance.auto`, `gc.auto`, `fetch.writeCommitGraph`, `credential.interactive=false`, `core.askPass=`, `core.excludesFile`, `core.ignoreCase`, `url.<base>.insteadOf`), `--version`, `-h`|`--help`, `--schema`.

Env: `GIT_DIR`, `GIT_INDEX_FILE`, `GIT_OBJECT_DIRECTORY`, `GIT_ALTERNATE_OBJECT_DIRECTORIES`, `GIT_CEILING_DIRECTORIES`, `GIT_CONFIG_COUNT`, `GIT_CONFIG_KEY_n`, `GIT_CONFIG_VALUE_n`, `GIT_CONFIG_GLOBAL`, `GIT_CONFIG_SYSTEM`, `GIT_CONFIG_NOSYSTEM`, `GIT_LITERAL_PATHSPECS`. No shell.

Pathspecs (`--`): prefixes, globs (`*`,`**/`,`?`,`[...]`), magic (`:(literal[,icase])`, `:(exclude[,icase])`, `:(top)`, `:!`, `:^`). Revs: `~[N]`, `^[N]`, `^{commit}`, `:0:<path>`. Unsupported cmds/opts exit `128` -> `--help`/`--schema`.

## Commands (55: 51 Git + `help`, `schema`, `update`, `upgrade`)

Legend: `[Q]`=`[-q|--quiet]`, `[F]`=`[-f|--force]`, `[D]`=`[--no-color] [--no-ext-diff] [--no-textconv] [--src-prefix=a/] [--dst-prefix=b/] [-M] [-w]`, `[P]`=`[-- <pathspecs...>]`, `[E]`=`[--end-of-options]`.

### CLI and updates

- `version` | `--version`: prints `git version 2.47.0 (ugit 0.6.12)`
- `help` | `-h` | `--help`; `schema` | `--schema`: usage/command list; JSON schema
- `update` | `upgrade`: `[-c|--check] [F] [-h|--help] [-V|--version]` (opt `GITHUB_TOKEN`; `.sha256` verify + atomic replace)

### Maintenance

- `gc`: `--auto` only. Packs one batch of up to 131072 loose objects from the primary object store when the loose-object count exceeds `gc.auto` (default 6700, nonpositive disables). An existing `ugit-gc.lock` in the object store skips the loose-object scan. A batch may shrink to fit the 129 MiB pack and 128 MiB inflated-data limits. GC stages and syncs replacement pack and index files before publishing the pack, then its index. It removes loose copies after verifying them in a primary pack or publishing both replacement files. Existing packs, refs, reflogs, and unreachable objects are retained.

### Status and history

- `status`: `--porcelain[=v1|v2] [-b|--branch] [--ignored] [--short] [-z] [--ahead-behind|--no-ahead-behind] [--untracked-files=normal|all|no] [--ignore-submodules=none] [P]`
- `diff`: `[D] [--cached|--staged] [--patch|--stat|--shortstat|--numstat|--raw|--name-only|--name-status] [--no-abbrev] [--quiet] [-z] [--diff-filter=U|R|RC] [--no-renames] [--no-index] [E] [<rev-or-range>|<from> <to>] [P]`
- `show`: `[D] [--stat] [--patch] [--name-status] [-z] [--diff-filter=R] [--diff-merges=first-parent] [--format=] [--pretty=tformat:%h %ad %s] [--date=iso-strict] [<rev>|<rev>:[./]<path>] [P]`
- `log`: `<base>..<tip> --format=<Moonraker> --max-count=100` | `[--oneline] [--stat|--name-only|--name-status|--raw|--numstat] [-z] [-M] [--root] [--diff-merges=first-parent] [--no-show-signature] [--no-relative] [--no-color] [-1|-n <N>|--max-count=<N>] [--since=<unix>] [--format=<spec>] [E] [<rev>] [P]`
- `blame`: `[-L <s,e>] [<rev>] [--] <path>`
- `describe`: `[--always] [--tags] [--long] [--dirty] [--abbrev=8] [<ref>]`
- `ls-files`: `[-o|--others] [-i|--ignored] [--directory] [-u] [--exclude-standard] [--exclude-from=<f>] [-z] [P]`
- `ls-tree`: `[-r] [--name-only] [-z] <rev> [P]`
- `rev-list`: `<ref|a..b> --count` | `--left-right --count <a>...<b>` | `--tags --max-count=1` | `<rev> --not --remotes` | `--parents --max-count=<N> [E] <rev>`
- `merge-base`: `--is-ancestor [--] <base> <tip>` | `<a> <b>`
- `rev-parse`: `HEAD` | `<ref>` | `--abbrev-ref HEAD` | `--symbolic-full-name <rev>` | `--show-toplevel` | `--[absolute-]git-dir` | `--git-common-dir` | `--is-inside-work-tree` | `[--path-format=absolute] --git-path <p>` (repeatable/combinable) | `--short[=<N>] <rev>` | `--verify [Q] [E] <rev>`

### References

- `for-each-ref`: `[--count=<N>] [--sort=-creatordate|-committerdate] [--contains=<rev>] [--merged=<rev>] [--format=<spec>] [<prefix...>]` (`%(refname[:short|:strip=N])`, `%(objectname|objecttype|symref|worktreepath)`, `%(upstream[:short|:remoteref|:track,nobracket])`, `%(push[:remotename])`, `%(committerdate:unix)`, `%00`, `%09`)
- `show-ref`: `[--head] [--branches|--heads] [--tags] [-d|--dereference] [-s|--hash[=<n>]] [--abbrev[=<n>]] [Q] [--] [<pattern>...]` | `--verify [Q] [--] <ref>...` | `--exists [--] <ref>` | `--exclude-existing[=<prefix>]`. Quiet verification returns 0 for existing refs and 1 for missing refs.
- `symbolic-ref`: `[Q] [--short] <ref>`
- `check-ref-format`: `<ref>` | `--branch <n>`
- `update-ref`: `[--no-deref] <ref> <new> [<old>]` | `[--no-deref] -d <ref> [<old>]` | `--stdin [-z] [--no-deref] [-m <msg>]`

### Objects and index

- `cat-file`: `-e <c>^{commit}` | `-t|-s|-p <rev>` | `--batch` | `--batch-check=%(objecttype|objectname)`
- `hash-object`: `[-w] <file>` | `--stdin-paths`
- `write-tree`; `read-tree`: `[-u] [--reset] <tree>` | `--empty`; `update-index`: `[-z] --index-info`
- `check-ignore`: `--stdin [-z] [Q]`; `check-attr`: `--all [-z] --stdin`; `fsck`: `--full`

### Configuration

- `config`: `--get|--get-all <k>` | `--get-regexp <pat>` | `--type=bool --get <k>` | `-l|--list [-z|--null] [--show-origin]` | `[--add] [--] <k> <v>`

### Branches and tags

- `branch`: `[--list] [--no-color] [-a|--all] [-r|--remotes] [--format=%(refname:short)] [-- <pat...>]` | `--show-current` | `--set-upstream-to=<up> [<br>]` | `--track <br> <start>` | `-d|-D [--] <n...>` | `-m [--] [<old>] <new>`
- `tag`: `[-l|--list]` | `<n> [<rev>]` | `-a <n> -m <msg> [<rev>]` | `-d <n>`

### Working tree and commits

- `checkout`: `[Q] [F] [--detach] <ref> [--]` | `[Q] [F] -b <br> [--track|--no-track] [<start>] [--]` | `[-q] -- <paths...>`
- `switch`: `[Q] [--detach] [--] <ref> [--]` | `[Q] -c <br> [<start>]`
- `merge`: `--abort` | `[--ff-only|--no-ff|--squash] [--no-verify] [-m <msg>] [--] <ref>` (stages 1-3)
- `rebase`: `--abort`; `cherry-pick`: `<commit>`
- `reset`: `--hard <ref> [--]` | `[Q] <ref> -- <paths...>`; `restore`: `[--staged] [--] <paths...>`
- `add`: `[-A] [--] [<paths...>]` (needs `-A` or path); `commit`: `[--no-verify] [Q] (-m <msg> | -F <p|-> | --amend [-m <msg> | -F <p|->])`
- `rm`: `[--cached] [-r] [Q] [--ignore-unmatch] [F] [--] <paths...>`; `mv`: `[F] [-k] [--] <src> <dst>`
- `clean`: `-fd` | `-d -f` | `-fd [Q] -- <paths...>` (keeps ignored + nested repos)
- `init`: `[Q] [--template=<dir>]`; `submodule`: `update [--init] [--recursive] [Q]` (always a no-op)
- `stash`: `list [--format=<spec>]` | `push [-u|--include-untracked] [Q] [-m <msg>]` | `pop [Q] [<stash>]`
- `worktree`: `list --porcelain [-z]` | `add [Q] [--no-track|--track] [--detach|-b <br>] <dir> [<base>]` (any flag order) | `unlock <dir>` | `remove [F] <dir>` | `prune`

### Remotes and transfer

- `remote`: `(none)` | `-v|--verbose` | `get-url [--push] <r>` | `set-url <r> <url>`
- `fetch`: `[--all] [-p|--prune] [--progress] [Q] [--no-tags] [--dry-run] [--porcelain] [--no-recurse-submodules] [F] [--] [<r>] [<refspecs...>]`
- `pull`: `(none)` | `--progress [--rebase] [<r> <commit>]` (linear replay via 3-way merge)
- `clone`: `[-b|--branch <br>] [--no-checkout] [--filter=blob:none] [Q] [--] <url> <dst>` (promisor lazy blob fetch if advertised, else full pack)
- `ls-remote`: `[--heads] [--tags] [--symref] [--] <r-or-url> [<refs...>]`; `push`: `[-u|--set-upstream] [--dry-run] [--] [<r>] [<refspecs...>]`

## Formats, Safety & Bounds

- **Formats**: public smart HTTP(S) SHA-1 (system CA/Zig TLS), loose zlib, pack v2/v3 (`OFS_DELTA`/`REF_DELTA`), `.idx` v2, index v2/v3 (stages 1-3), linked worktrees (`gitdir`/commondir). Excludes SSH, file transport, credential helpers, filters, hooks, SHA-256, sparse indexes, submodule checkout, custom text conversion, arbitrary revs.
- **Submodules/Shallow/Sparse**: tracked gitlinks kept on staging (`status`/`diff` compare submodule `HEAD` vs recorded OID, ignoring dirty worktree; uninitialized keeps OID). Existing `.git/shallow` works (root commits, commit-graph off, `fetch` preserves depth; no `--depth`). Existing `sparse-checkout` preserved (skip-worktree entries stay in index, are not reported as deleted, and are not written by `checkout`/`reset`/`merge`/`pull`/`stash pop`; existing excluded files treated normally; manual skip-worktree/assume-unchanged kept).
- **Safety**: validates OIDs, pkt-lines, inflated sizes, checksums, delta offsets, tree/ref paths (rejects `.git`, traversal, duplicates, file/dir collisions); source files checked before applying a tree. Lock+fsync+rename for index/refs; checked parent handles for worktrees (`reset` holds `index.lock`). Copies (`worktree add` verified clean files, cross-device `mv`) try Linux `FICLONE` (`0x40049409`) without following symlinks, else 64 KiB streaming I/O. An I/O failure can leave a partially changed working tree and returns an error (no rollback journal); unsafe under hostile concurrent mutation. `merge`/`cherry-pick` fail before the first change if index!=`HEAD` or target files have local edits. Index stores stat times only for ugit-written/checked content (edited files stay modified after `restore --staged`, `reset -- <paths>`, `read-tree`).
- **Bounds** (error limits, not printer RAM guarantees; transfer/pack buffers live in RAM and can exceed AD5M free RAM; unprofiled on hardware)
  - `argv` 4096×4096B
  - `pathspecs` 1024×4096B
  - `diff` 2M lines / 1024 Myers (fallback del/ins)
  - commit msg 1 MiB
  - `cat-file --batch-check` 100k×4096B
  - inflated obj 64 MiB
  - copy 256 MiB
  - local pack/`.idx` 16 GiB / 32M objs (inline `.idx`<=64 KiB, <=256 KiB total; `MADV_RANDOM` mmap<=64 MiB 64-bit, 2 MiB paged seek above)
  - net pack/meta 64 MiB / 1M objs
  - ref adv 8 MiB
  - refs 100k
  - worktree/index 2M paths (256 MiB)
  - commits 4M (<=128 parents)
  - delta depth 64, aggregate inflated chain 64 MiB
  - pack directory entries / linked worktrees 1024
  - ignore 4096B / 256 states / 1M steps.
  - The directory ignore cache holds at most 100k rule sets and 100k rules. Missing files use a separate 8192-entry cache. Further misses are uncached.

Specs: [gitprotocol-pack](https://git-scm.com/docs/gitprotocol-pack), [gitformat-pack](https://git-scm.com/docs/gitformat-pack), [gitformat-index](https://git-scm.com/docs/gitformat-index).
