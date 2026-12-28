# ugit

[![CI](https://github.com/maci0/ugit/actions/workflows/ci.yml/badge.svg)](https://github.com/maci0/ugit/actions/workflows/ci.yml)

GPL-3.0-only. See [LICENSE](LICENSE); the bundled Zig standard-library notice
is in [ZIG_LICENSE](ZIG_LICENSE).

A fast, static **subset of Git** (54 commands: 50 Git subcommands plus `help`, `schema`, `update`, `upgrade`) written entirely in Zig
0.17.1. Runtime repository access, pack/delta handling, `commit-graph` walks,
smart HTTP(S), TLS, Linux `FICLONE` reflink copies, and working-tree changes
use Zig and its standard library.
No Git subprocess, libgit2, libc, curl, or other runtime helper is used.

- **Supported & omitted Git features (with rationale):** [docs/FEATURES.md](docs/FEATURES.md)
- **Side-by-side benchmarks vs system Git (Top 10 monorepos):** [docs/BENCHMARKS.md](docs/BENCHMARKS.md)
- **Command contract & input bounds:** [docs/CONTRACT.md](docs/CONTRACT.md)
- **Coding standard & safety review:** [AGENTS.md](AGENTS.md), [docs/MISRA-REVIEW.md](docs/MISRA-REVIEW.md)

![ugit vs System Git across Top 10 Largest Active Git Monorepos](docs/assets/top10_megarepos_speedup.svg)

## Quickstart

Install the latest verified static binary (`x86_64` or `armv7l`) into `~/.local/bin/ugit`:

```sh
curl -fsSL https://raw.githubusercontent.com/maci0/ugit/main/install.sh | sh
```

Optional overrides: `UGIT_INSTALL_DIR` (default `~/.local/bin`) and `UGIT_VERSION` (default latest release, e.g. `v0.6.10`).

To inspect supported commands or self-update an existing installation:

```sh
ugit --help          # human-readable usage and supported commands
ugit --schema        # machine-readable JSON command schema
ugit update          # or: ugit upgrade (verifies .sha256 and replaces binary)
ugit update --check  # report latest release without installing
```

Unimplemented Git subcommands exit `128` with an error pointing to `ugit --help` and `ugit --schema`.

## Build

```sh
zig build
zig build -Dtarget=arm-linux-musleabihf -Dcpu=cortex_a7 --prefix zig-out/arm
```

`zig build` defaults to stripped `ReleaseFast` (override with `-Doptimize=debug|safe|small|fast`). The executable is `zig-out/bin/ugit`. An updater invokes it with Git's argv,
for example:

```sh
ugit -C /path/to/repository fetch origin --prune --progress
ugit -C /path/to/repository describe --always --tags --long --dirty --abbrev=8
```

An isolated `git` symlink to `ugit` can provide the command name expected by
Moonraker/Phobos. Keep that directory separate from the system Git installation.
This project does not install that alias or change printer services.

## Verify

The lint command needs the checker revision that CI uses:

```sh
git clone https://github.com/maci0/misra-zig .scratch/misra-zig
git -C .scratch/misra-zig checkout 0f1747715d55ba9fbeb5d40e622f6fd9fd521e96
```

```sh
zig fmt --check build.zig build.zig.zon tests.zig src
zig test tests.zig -target x86_64-linux-musl -Odebug
zig test tests.zig -target x86_64-linux-musl -Osafe
zig run -Odebug .scratch/misra-zig/tools/misra_lint.zig -- --root tests.zig build.zig tests.zig src/*.zig
zig build
python tests/conformance.py
```

The conformance test needs Python 3 and Git as an oracle and fixture server.
Run it without `GIT_*` variables: its Git processes inherit the environment.
It creates owned temporary repositories under `.scratch`, binds HTTP only to
localhost, clears `PATH` for ugit, and removes its fixtures afterwards. It checks
read results and exit statuses, filtered clone and lazy blobs, incremental
updates, linked worktrees, detached HEAD, recovery, ignored files, nested
repositories, quoting, and rejection of a malicious tree.

The implementation targets public HTTP(S), SHA-1 updater repositories with
ordinary working trees and Git's default text behavior. It has not been
installed or memory-profiled on the printer. Review the documented bounds and
format restrictions before using it as the printer's Git replacement.

## Releases

Download static Linux x86-64 or ARM Cortex-A7 archives from
[GitHub Releases](https://github.com/maci0/ugit/releases). Each includes the
executable, source commit metadata, documentation and license notices. Check
`SHA256SUMS` before extracting; corresponding source is available at the release
tag and in GitHub's tagged source archives.

The [CI/release workflow](.github/workflows/ci.yml) runs formatting, MISRA-Zig,
unit tests and Git conformance before building verified static artifacts. The
packaged x86-64 binary is tested again. Only a matching annotated release tag
on a commit already on `main` can publish a release. The downloaded draft assets
are verified before publication. See [docs/RELEASING.md](docs/RELEASING.md).
