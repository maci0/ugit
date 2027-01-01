# Git compatibility

Use `ugit --schema` to check the installed build and the
[command contract](CONTRACT.md) for accepted arguments on this branch.
Unsupported commands and options exit with status 128.

## Common workflows

| Task | Coverage | Limits |
| --- | --- | --- |
| Inspect a repository | [Status, diff and history](CONTRACT.md#status-and-history) | SHA-1 repositories with index v2/v3 and pack v2/v3. Commit graphs can be single or split. |
| Check a reference | [Reference commands](CONTRACT.md#references) | `show-ref --verify --quiet -- <ref>` returns 0 for a match and 1 for a missing ref. |
| Create a repository | [Working tree commands](CONTRACT.md#working-tree-and-commits) | `init` lacks `--bare` and `-b`. |
| Transfer changes | [Remotes and transfer](CONTRACT.md#remotes-and-transfer) | Public smart HTTP(S). No remote add, remove or rename. Push lacks force, delete and tags. |
| Pack loose objects | [Automatic GC](CONTRACT.md#maintenance) | Only `gc --auto`. No full repack or pruning. |

## Partial support

- `stash`: `list`/`push [-m|-u]`/`pop` (no `apply`/`drop`/`-p`/branch; headless save/restore).
- `merge`: FF/`--ff-only`/`--no-ff`/`--squash`, 3-way stages 1-3, `--abort` (no octopus or custom drivers).
- `rebase`: `pull --rebase` linear replay + `rebase --abort` (no interactive `$EDITOR`).
- `cherry-pick`: single commit (no `--no-commit`/`--abort`/ranges).
- `submodule`: accepts `update [--init] [--recursive] [-q]` as a no-op (no `add`/`sync`/`foreach`/`deinit` or checkout).
- Shallow & sparse: reads/fetches/checks existing `--depth` repos (no create/deepen); preserves cone/non-cone `sparse-checkout` skip-worktree (no `sparse-checkout` cmd or sparse index).

## Workflows that require another client

- **Transport and storage** — SSH, `git://`, dumb HTTP, credential helpers and SHA-256 repositories.
- **External programs** — hooks, clean/smudge filters, LFS, external diff and merge drivers, GPG or SSH signing. ugit accepts `--no-show-signature`.
- **Content conversion** — CRLF normalization, `core.autocrlf` and `ident`. ugit hashes raw bytes.
- **Interactive editing** — patch or interactive staging, `revert` and `rerere`.
- **History tools** — `grep`, `bisect`, `shortlog`, `whatchanged`, `notes` and the `reflog` viewer. ugit still writes reflogs.
- **Maintenance and export** — `repack`, `prune`, `pack-objects`, `archive`, `bundle` and `fast-export`.
