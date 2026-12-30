# ugit Feature Support Matrix

Static pure-Zig **Git subset** (54 commands: 50 Git + `help`, `schema`, `update`, `upgrade`; zero libc/subprocesses/libgit2) for updaters, coding agents, and CI. Unsupported subcommands exit `128` -> `--help`/`--schema`.

- **Supported (✅, conformance-tested)**: All 54 accepted commands in [CONTRACT.md](CONTRACT.md) except the partial ones below; includes `init` (no `--bare`/`-b`), `remote` (`get-url`/`set-url`/`-v`; no `add`/`remove`/`rename`), `push` (no `--force`/`--delete`/`--tags`), SHA-1 (`pack` v2/v3, `.idx` v2, `index` v2/v3, `commit-graph` v1/split), smart HTTP(S)/TLS, Linux `FICLONE` reflinks, and symlink/path hardening.
- **Partial (⚠️)**:
  - `stash`: `list`/`push [-m|-u]`/`pop` (no `apply`/`drop`/`-p`/branch; headless save/restore).
  - `merge`: FF/`--ff-only`/`--no-ff`/`--squash`, 3-way stages 1-3, `--abort` (no octopus or custom drivers).
  - `rebase`: `pull --rebase` linear replay + `rebase --abort` (no interactive `$EDITOR`).
  - `cherry-pick`: single commit (no `--no-commit`/`--abort`/ranges).
  - `submodule`: accepts `update [--init] [--recursive] [-q]` as a no-op (no `add`/`sync`/`foreach`/`deinit` or checkout).
  - Shallow & sparse: reads/fetches/checks existing `--depth` repos (no create/deepen); preserves cone/non-cone `sparse-checkout` skip-worktree (no `sparse-checkout` cmd or sparse index).
- **Not Supported (❌)**: `grep`/`bisect`/`shortlog`/`whatchanged`/`reflog` viewer (reflogs still written; `rg`/`grep`/`log`/`rev-list` suffice); interactive staging (`-p`/`-i`)/`revert`/`rerere` (TTY/human caches); SSH/`git://`/dumb HTTP/credential helpers (subprocesses/legacy protocols); `gc`/`repack`/`prune`/`pack-objects` (`buildPack` internal for `push`)/`archive`/`bundle`/`fast-export`/`notes` (binary/RAM bloat); SHA-256 (explicitly rejected; doubles OID width); hooks/external filters (`clean`/`smudge`/LFS)/diff-merge drivers/GPG-SSH signing (never executed; `--no-show-signature` accepted; zero-subprocess security boundary); CRLF/`core.autocrlf`/`ident` (raw byte-preserving hashing).
