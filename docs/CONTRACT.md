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

ugit accepts repeatable global options `-C <directory>`, `--no-pager`, and
`-c core.quotePath={false,true}` before a command. No shell is used.
There are 41 command families (18 Moonraker/Phobos updater families plus
`diff`, `show`, `blame`, `ls-files`, `show-ref`, `tag`, `ls-tree`,
`hash-object`, `switch`, `merge`, `symbolic-ref`, `check-ref-format`,
`update-ref`, `write-tree`, `read-tree`, `add`, `commit`, `restore`,
`worktree`, `rebase`, `cherry-pick`, `ls-remote`, and `push`):

| Command | Caller forms |
| --- | --- |
| `status` | `--porcelain [-b] [--ignored]`; `--short [--branch] [-- <pathspecs...>]` |
| `branch` | `[--list] [--no-color] [-a\|--all] [-r\|--remotes] [--format=%(refname:short)] [-- <pattern...>]`; `-d\|-D [--] <name...>`; `-m [--] [<old>] <new>` |
| `config` | `--get <key>` |
| `remote` | no arguments; `-v\|--verbose`; `get-url <remote>`; `set-url <remote> <url>` |
| `fetch` | `[--all] [--prune\|-p] [--progress] [--quiet\|-q] [--no-tags] [--] [<remote>] [<refspec>]` |
| `rev-parse` | `HEAD`; `<ref>` (including `~[N]`/`^[N]`/`^{commit}`); `--abbrev-ref HEAD`; `--show-toplevel`; `--git-dir`; `--git-common-dir`; `--is-inside-work-tree`; `--short[=<N>] <rev>`; `--verify [-q\|--quiet] [--end-of-options] <rev>` |
| `describe` | caller combinations of `--always --tags --long --dirty --abbrev=8` and an optional ref |
| `rev-list` | `<ref> --count`; `<base>..<tip> --count`; `--left-right --count <a>...<b>`; `--tags --max-count=1` |
| `merge-base` | `--is-ancestor <base> <tip>`; `<a> <b>` |
| `log` | `<base>..<tip> --format=<Moonraker format> --max-count=100`; `[--oneline] [--stat\|--name-only\|--name-status] [--no-color] [-1] [-n <count>] [--max-count=<count>] [--since=<unix-seconds>] [--format=%s\|%B] [--end-of-options] [<rev>] [-- <pathspecs...>]` |
| `for-each-ref` | `[--count=<N>] [--sort=-creatordate] [--contains=<rev>] [--merged=<rev>] --format=<Moonraker format> refs/tags`; `[--count=<N>] --format=%(refname)%09%(objectname) [<prefix>]` |
| `pull` | `--progress [--rebase] [<remote> <commit>]` |
| `checkout` | `[-q\|--quiet] [-f\|--force] [--detach] <branch-or-ref> [--]`; `[-q\|--quiet] [-f\|--force] -b <new-branch> [<start>] [--]`; `-q -- .` |
| `switch` | `[-q\|--quiet] [--detach] [--] <branch-or-ref> [--]`; `[-q\|--quiet] -c <new-branch> [<start>]` |
| `merge` | `--abort`; `[--ff-only\|--no-ff\|--squash] [--no-verify] [-m <msg>] [--] <ref>` |
| `rebase` | `--abort` |
| `cherry-pick` | `<commit>` |
| `reset` | `--hard <ref> [--]` |
| `clone` | `--branch <branch> --filter=blob:none <url> <destination>` |
| `cat-file` | `-e <commit>^{commit}`; `-t <rev>`; `-s <rev>`; `-p <rev>`; `--batch-check=%(objecttype)` |
| `fsck` | `--full` |
| `clean` | `-fd`; `-d -f` |
| `diff` | `[--no-color] [--cached\|--staged] [--stat\|--shortstat\|--name-only\|--name-status] [--quiet] [-z] [--diff-filter=U] [--no-renames] [--end-of-options] [<rev-or-range> \| <from> <to>] [-- <pathspecs...>]` (including `<a>..<b>` and `<a>...<b>`) |
| `show` | `[--no-color] [--stat] [--patch] [--pretty=tformat:%h %ad %s] [--date=iso-strict] [<rev>\|<rev>:<path>] [-- <pathspecs...>]` |
| `blame` | `[-L <start>,<end>] [<rev>] [-- <path>]` (or `[-L <start>,<end>] [<rev>] <path>`) |
| `ls-files` | `[--others] [--exclude-standard] [-z] [-- <pathspecs...>]` |
| `ls-tree` | `[-r] [--name-only] <rev>` |
| `hash-object` | `[-w] <file>` |
| `show-ref` | `[--heads] [--tags]` |
| `tag` | `[-l\|--list]`; `<name> [<rev>]`; `-a <name> -m <msg> [<rev>]`; `-d <name>` |
| `symbolic-ref` | `[-q\|--quiet] <ref>` |
| `check-ref-format` | `--branch <name>` |
| `update-ref` | `[--no-deref] <ref> <new> [<old>]`; `[--no-deref] -d <ref> [<old>]` |
| `write-tree` | no arguments |
| `read-tree` | `[-u] [--reset] <tree>` |
| `add` | `[-A] [--] [<paths...>]` |
| `commit` | `[--no-verify] [--quiet\|-q] [--amend] [-m <msg>] [-F <path\|->] ` |
| `restore` | `[--staged] [--] <paths...>` |
| `worktree` | `list --porcelain`; `add [-q\|--quiet] [--detach \| -b <branch>] <dir> [<base>]`; `unlock <dir>`; `remove [-f\|--force] <dir>`; `prune` |
| `ls-remote` | `[--heads] [--tags] [--] <remote-or-url> [<refs...>]` |
| `push` | `[--set-upstream\|-u] [--dry-run] [--] [<remote>] [<refspec>...]` |

Pathspecs after `--` support literal prefixes, globs (`*`, `**/`, `?`, `[...]`),
and exclusion/case-insensitive magic (`:(exclude)`, `:(exclude,icase)`, `:(top)`,
`:!`, `:^`). Revision expressions support `~[N]`, `^[N]`, and `^{commit}`
stepping. The changelog, tag, and `show` formats are fixed constants in
`src/display.zig` and `src/diff.zig`. Generic Git format languages are outside
this contract. Dead Moonraker config setter helpers, and Git commands appearing
only in Phobos fixture setup, do not expand the runtime surface. Unsupported
commands and options return an error.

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

Network object IDs, packet lengths, inflated sizes, pack/index checksums, tree
paths, delta offsets and reference paths are validated. Index/ref replacement
uses exclusive lock files, file synchronization and rename. Worktree files are
replaced through checked parent handles, and `reset` holds `index.lock` while
it changes the working tree. An I/O failure can leave a partially changed
working tree and returns an error; there is no whole-tree rollback journal.

`clean` preserves ignored files and nested repositories. Source files are
checked before applying a tree. `.git`, traversal, duplicate tree entries and
file/directory prefix collisions are rejected. Mutations are not advertised as
safe against a hostile process concurrently rewriting the same repository.

## Fixed bounds

| Input | Bound |
| --- | --- |
| CLI argv | 256 arguments, 4096 bytes per argument |
| Pathspecs | 256 pathspecs, 4096 bytes per pathspec |
| Diff lines / Myers edit distance | 200,000 lines, 1024 edit distance (fallback to delete-all/insert-all) |
| Commit message (`-m` / `-F`) | 1 MiB |
| `cat-file --batch-check` stdin | 100,000 lines, 4096 bytes per line |
| Inflated object | 16 MiB |
| Local pack / index file (streamed) | 16 GiB, 32,000,000 objects (seeked `.idx` above 2 MiB) |
| Network transfer pack / metadata file | 64 MiB, 1,000,000 objects |
| Ref advertisement | 8 MiB |
| Refs | 100,000 |
| Worktree / index paths | 500,000 |
| Commits | 4,000,000 |
| Delta depth | 64 |
| Aggregate inflated delta chain | 64 MiB |
| Commit parents | 64 |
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
