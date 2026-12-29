# Updater command contract

Scope is the union of runtime Git calls in these source snapshots, including
shared version discovery and Feather recovery, not commands
used only to create test fixtures:

- Printer `/opt/config/mod/.root/moonraker/components/update_manager/git_deploy.py`,
  read from Forge-X 1.4.2 on 2026-10-31. SHA-256:
  `73361916310ad82335e3b39814822be3827cd733f242a1f79cff27af74d224aa`.
- Phobos `src/components/update_manager.zig`, commit
  `6d2a94283ce257abc744b22b4312515f08176f8e`. SHA-256:
  `899c980443063e0c8afc89a8eb8ffba526ce1fe6e5c05da5013ed9c269b0ec10`.

- Forge-X vendored `moonraker/utils/__init__.py`, SHA-256
  `f9252faa005cfb31993d48c2ef87a2f31422e9944a079d759e8a82ff1e566c3b`.
- Phobos `src/components/feather_updates.zig`, SHA-256
  `38dae9a5c08cc63e7ba01015504033cea30cb7bdd41240f878ae8e39816cbd45`.
- Upstream `getpaseo/paseo` (`packages/`, `plugins/`), commit
  `c8c62e4`.

ugit accepts repeatable global options `-C <directory>`, `--no-pager`,
--no-optional-locks, `--literal-pathspecs`, and `-c <key>=<value>`
(`core.quotePath`, `core.fsmonitor`, `safe.bareRepository`,
`diff.suppressBlankEmpty`, `maintenance.auto`, `gc.auto`,
`fetch.writeCommitGraph`, `core.excludesFile`, `core.ignoreCase`,
`url.<base>.insteadOf`) before a command, plus `--version`, `--help` / `-h`,
`--schema`, and environment variables `GIT_DIR`, `GIT_INDEX_FILE`,
`GIT_OBJECT_DIRECTORY`, `GIT_ALTERNATE_OBJECT_DIRECTORIES`,
`GIT_CEILING_DIRECTORIES`, `GIT_CONFIG_COUNT` / `GIT_CONFIG_KEY_n` /
`GIT_CONFIG_VALUE_n`, `GIT_CONFIG_GLOBAL`, `GIT_CONFIG_SYSTEM`,
`GIT_CONFIG_NOSYSTEM`, and `GIT_LITERAL_PATHSPECS`. No shell is used.
There are 54 commands (50 Git subcommands plus `help`, `schema`, `update`, and
`upgrade`):

| Command | Caller forms |
| --- | --- |
| `--version` / `version` | prints `git version 2.47.0 (ugit 0.6.11)` |
| `--help` / `-h` / `help` | prints usage, global options, and the full list of implemented commands |
| `--schema` / `schema` | prints the machine-readable JSON schema of supported global options and commands |
| `update` / `upgrade` | `[-c\|--check] [-f\|--force] [-h\|--help] [-V\|--version]` (uses optional `GITHUB_TOKEN`; verifies `.sha256` and atomically replaces running executable) |
| `status` | `--porcelain[=v1\|v2] [-b\|--branch] [--ignored] [--short] [-z] [--ahead-behind\|--no-ahead-behind] [--untracked-files=normal\|all\|no] [--ignore-submodules=none] [-- <pathspecs...>]` |
| `branch` | `[--list] [--no-color] [-a\|--all] [-r\|--remotes] [--format=%(refname:short)] [-- <pattern...>]`; `--show-current`; `--set-upstream-to=<upstream> [<branch>]`; `--track <branch> <start>`; `-d\|-D [--] <name...>`; `-m [--] [<old>] <new>` |
| `config` | `--get <key>`; `--get-all <key>`; `--get-regexp <pattern>`; `--type=bool --get <key>`; `--list\|-l [--null\|-z] [--show-origin]`; `[--add] [--] <key> <value>` |
| `remote` | no arguments; `-v\|--verbose`; `get-url [--push] <remote>`; `set-url <remote> <url>` |
| `fetch` | `[--all] [--prune\|-p] [--progress] [--quiet\|-q] [--no-tags] [--dry-run] [--porcelain] [--no-recurse-submodules] [--force\|-f] [--] [<remote>] [<refspecs...>]` |
| `rev-parse` | `HEAD`; `<ref>` (including `~[N]`/`^[N]`/`^{commit}`, `:0:<path>`); `--abbrev-ref HEAD`; `--symbolic-full-name <rev>`; `--show-toplevel`; `--git-dir`; `--absolute-git-dir`; `--git-common-dir`; `--is-inside-work-tree`; `[--path-format=absolute] --git-path <path>` (repeatable/combinable); `--short[=<N>] <rev>`; `--verify [-q\|--quiet] [--end-of-options] <rev>` |
| `describe` | caller combinations of `--always --tags --long --dirty --abbrev=8` and an optional ref |
| `rev-list` | `<ref> --count`; `<base>..<tip> --count`; `--left-right --count <a>...<b>`; `--tags --max-count=1`; `<rev> --not --remotes`; `--parents --max-count=<N> [--end-of-options] <rev>` |
| `merge-base` | `--is-ancestor [--] <base> <tip>`; `<a> <b>` |
| `log` | `<base>..<tip> --format=<Moonraker format> --max-count=100`; `[--oneline] [--stat\|--name-only\|--name-status\|--raw\|--numstat] [-z] [-M] [--root] [--diff-merges=first-parent] [--no-show-signature] [--no-relative] [--no-color] [-1] [-n <count>] [--max-count=<count>] [--since=<unix-seconds>] [--format=<spec>] [--end-of-options] [<rev>] [-- <pathspecs...>]` |
| `for-each-ref` | `[--count=<N>] [--sort=-creatordate\|-committerdate] [--contains=<rev>] [--merged=<rev>] [--format=<spec>] [<prefix...>]` (supporting `%(refname)`, `%(refname:short)`, `%(refname:strip=N)`, `%(objectname)`, `%(objecttype)`, `%(symref)`, `%(upstream)`, `%(upstream:short)`, `%(upstream:remoteref)`, `%(upstream:track,nobracket)`, `%(push)`, `%(push:remotename)`, `%(worktreepath)`, `%(committerdate:unix)`, `%00`, `%09`) |
| `pull` | no arguments; `--progress [--rebase] [<remote> <commit>]` |
| `checkout` | `[-q\|--quiet] [-f\|--force] [--detach] <branch-or-ref> [--]`; `[-q\|--quiet] [-f\|--force] -b <new-branch> [--track\|--no-track] [<start>] [--]`; `[-q] -- <paths...>` |
| `switch` | `[-q\|--quiet] [--detach] [--] <branch-or-ref> [--]`; `[-q\|--quiet] -c <new-branch> [<start>]` |
| `merge` | `--abort`; `[--ff-only\|--no-ff\|--squash] [--no-verify] [-m <msg>] [--] <ref>` |
| `rebase` | `--abort` |
| `cherry-pick` | `<commit>` |
| `reset` | `--hard <ref> [--]`; `[-q\|--quiet] <ref> -- <paths...>` |
| `clone` | `[--branch\|-b <branch>] [--no-checkout] [--filter=blob:none] [-q\|--quiet] [--] <url> <destination>` |
| `cat-file` | `-e <commit>^{commit}`; `-t <rev>`; `-s <rev>`; `-p <rev>`; `--batch-check=%(objecttype)`; `--batch-check=%(objectname)`; `--batch` |
| `fsck` | `--full` |
| `clean` | `-fd`; `-d -f`; `-fd [-q\|--quiet] -- <paths...>` |
| `diff` | `[--no-color] [--no-ext-diff] [--no-textconv] [--src-prefix=a/] [--dst-prefix=b/] [-M] [-w] [--cached\|--staged] [--patch\|--stat\|--shortstat\|--numstat\|--raw\|--name-only\|--name-status] [--no-abbrev] [--quiet] [-z] [--diff-filter=U\|R\|RC] [--no-renames] [--no-index] [--end-of-options] [<rev-or-range> \| <from> <to>] [-- <pathspecs...>]` |
| `show` | `[--no-color] [--no-ext-diff] [--no-textconv] [--src-prefix=a/] [--dst-prefix=b/] [-M] [-w] [--stat] [--patch] [--name-status] [-z] [--diff-filter=R] [--diff-merges=first-parent] [--format=] [--pretty=tformat:%h %ad %s] [--date=iso-strict] [<rev>\|<rev>:[./]<path>] [-- <pathspecs...>]` |
| `blame` | `[-L <start>,<end>] [<rev>] [-- <path>]` (or `[-L <start>,<end>] [<rev>] <path>`) |
| `ls-files` | `[--others\|-o] [--ignored\|-i] [--directory] [-u] [--exclude-standard] [--exclude-from=<file>] [-z] [-- <pathspecs...>]` |
| `ls-tree` | `[-r] [--name-only] [-z] <rev> [-- <pathspecs...>]` |
| `hash-object` | `[-w] <file>`; `--stdin-paths` |
| `show-ref` | `[--heads] [--tags]`; `--verify [-q\|--quiet] <ref>` |
| `tag` | `[-l\|--list]`; `<name> [<rev>]`; `-a <name> -m <msg> [<rev>]`; `-d <name>` |
| `symbolic-ref` | `[-q\|--quiet] [--short] <ref>` |
| `check-ref-format` | `<ref>`; `--branch <name>` |
| `update-ref` | `[--no-deref] <ref> <new> [<old>]`; `[--no-deref] -d <ref> [<old>]`; `--stdin [-z] [--no-deref] [-m <msg>]` |
| `write-tree` | no arguments |
| `read-tree` | `[-u] [--reset] <tree>`; `--empty` |
| `add` | `[-A] [--] [<paths...>]` |
| `commit` | `[--no-verify] [--quiet\|-q] [--amend] [-m <msg>] [-F <path\|->] ` |
| `restore` | `[--staged] [--] <paths...>` |
| `worktree` | `list --porcelain [-z]`; `add [-q\|--quiet] [--no-track\|--track] [--detach \| -b <branch>] <dir> [<base>]` (flags in any order); `unlock <dir>`; `remove [-f\|--force] <dir>`; `prune` |
| `ls-remote` | `[--heads] [--tags] [--symref] [--] <remote-or-url> [<refs...>]` |
| `push` | `[--set-upstream\|-u] [--dry-run] [--] [<remote>] [<refspec>...]` |
| `check-ignore` | `--stdin [-z] [-q\|--quiet]` |
| `check-attr` | `--all [-z] --stdin` |
| `init` | `[-q\|--quiet] [--template=<dir>]` |
| `rm` | `[--cached] [-r] [-q\|--quiet] [--ignore-unmatch] [-f\|--force] [--] <paths...>` |
| `mv` | `[-f\|--force] [-k] [--] <src> <dst>` |
| `update-index` | `[-z] --index-info` |
| `stash` | `list [--format=<spec>]`; `push [-u\|--include-untracked] [-q\|--quiet] [-m <msg>]`; `pop [-q\|--quiet] [<stash>]` |
| `submodule` | `update [--init] [--recursive] [-q\|--quiet]` (no-op when `.gitmodules` absent) |

Pathspecs after `--` support literal prefixes, globs (`*`, `**/`, `?`, `[...]`),
and exclusion/literal/case-insensitive magic (`:(literal)`, `:(literal,icase)`,
`:(exclude)`, `:(exclude,icase)`, `:(top)`, `:!`, `:^`). Revision expressions
support `~[N]`, `^[N]`, `^{commit}`, and `:0:<path>` index lookups. Unsupported
commands and options exit `128` with an error pointing to `ugit --help` and
`ugit --schema`.

Moonraker fetches and checks ancestry before choosing reset, checkout, or pull.
`pull --rebase` replays linear local commits onto the fetched upstream via the
3-way merge engine; `merge` supports fast-forward, `--ff-only`, `--no-ff`,
`--squash`, conflict recording (stages 1–3), and `--abort`. Local staging,
committing, snapshotting (`write-tree`/`read-tree`), linked worktree lifecycle,
`cherry-pick`, `ls-remote`, and smart-HTTP `push` are supported.

Clone requests `blob:none` when the server advertises filtering. Omitted blobs
are fetched by object ID for checkout, with promisor metadata and pack indexes
written in Git's formats. A server without filtering supplies a full pack.

## Repository and transport formats

The target is a public smart HTTP(S) SHA-1 repository. HTTPS certificate checking
uses the system CA store through Zig's HTTP client. SSH, file transports,
credential helpers, external filters, hook execution, and SHA-256 repositories
are outside this target configuration.

Supported storage is loose zlib objects, pack versions 2/3, pack-index version 2,
and ordinary Git index versions 2/3 (including unmerged stages 1–3). Both
OFS_DELTA and REF_DELTA are decoded. Gitdir pointers and common directories are
followed for linked worktrees. Sparse indexes, submodule checkout, custom text
conversion, and arbitrary revision expressions are not implemented. Existing
repositories must use the target configuration; this is not a general
replacement for Git.

Tracked submodules remain gitlink entries during staging. Status and diff compare
the checked-out submodule's HEAD with the recorded commit. They do not inspect
uncommitted changes inside the submodule. An uninitialized submodule directory
keeps the recorded commit.

Shallow repositories made by Git work: the commits in `.git/shallow` count as
having no parents, the commit-graph is not used, and `fetch` keeps the depth.
`clone` and `fetch` have no `--depth`, so ugit does not create or deepen one.

Sparse checkouts made by `git sparse-checkout` are kept: excluded files stay in
the index with the skip-worktree flag, are not reported as deleted, and are not
written by `checkout`, `reset`, `merge`, `pull`, or `stash pop`. An excluded file
that exists anyway is treated like any other. Skip-worktree and assume-unchanged
flags set by hand survive index writes.

Network object IDs, packet lengths, inflated sizes, pack/index checksums, tree
paths, delta offsets and reference paths are validated. Index/ref replacement
uses exclusive lock files, file synchronization and rename. Worktree files are
replaced through checked parent handles, and `reset` holds `index.lock` while
it changes the working tree. File copies (including `worktree add` from verified
clean source files and cross-device `mv`) always attempt Linux `FICLONE`
(`0x40049409`) copy-on-write reflinks first without following symlinks and fall
back to bounded 64 KiB streaming I/O when unsupported. An I/O failure can leave
a partially changed working tree and returns an error; there is no whole-tree
rollback journal.

`merge` and `cherry-pick` fail before the first change when the index differs
from `HEAD` or when a file they would write has local changes. The index records
file times only for content that ugit wrote or checked, so an edited file stays
modified after `restore --staged`, `reset -- <paths>`, and `read-tree`.

`clean` preserves ignored files and nested repositories. Source files are
checked before applying a tree. `.git`, traversal, duplicate tree entries and
file/directory prefix collisions are rejected. Mutations are not advertised as
safe against a hostile process concurrently rewriting the same repository.

## Fixed bounds

| Input | Bound |
| --- | --- |
| CLI argv | 4096 arguments, 4096 bytes per argument |
| Pathspecs | 1024 pathspecs, 4096 bytes per pathspec |
| Diff lines / Myers edit distance | 200,000 lines, 1024 edit distance (fallback to delete-all/insert-all) |
| Commit message (`-m` / `-F`) | 1 MiB |
| `cat-file --batch-check` stdin | 100,000 lines, 4096 bytes per line |
| Inflated object | 64 MiB |
| File copy (reflink fallback) | 256 MiB |
| Local pack / index file (streamed) | 16 GiB, 32,000,000 objects (inline `.idx` <= 64 KiB up to 256 KiB total, `MADV_RANDOM` mmap <= 64 MiB on 64-bit, 2 MiB paged seek above) |
| Network transfer pack / metadata file | 64 MiB, 1,000,000 objects |
| Ref advertisement | 8 MiB |
| Refs | 100,000 |
| Worktree / index paths | 2,000,000 (256 MiB index file) |
| Commits | 4,000,000 |
| Delta depth | 64 |
| Aggregate inflated delta chain | 64 MiB |
| Commit parents | 128 |
| Pack directory entries / linked worktrees | 1024 |
| Ignore rule / path | 4096 bytes |
| Ignore matcher | 256 pending states, 1,000,000 steps |

These are error boundaries, not promises about printer RAM use. Transfer and
pack buffers are currently held in memory; their peak can exceed the free RAM
on an AD5M. The binary's small size does not establish its runtime memory budget.
No printer deployment or hardware-memory validation was performed.

Protocol references: [Git pack transport](https://git-scm.com/docs/gitprotocol-pack),
[pack/index format](https://git-scm.com/docs/gitformat-pack), and
[working index format](https://git-scm.com/docs/gitformat-index).
