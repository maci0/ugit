# ugit

[![CI](https://github.com/maci0/ugit/actions/workflows/ci.yml/badge.svg)](https://github.com/maci0/ugit/actions/workflows/ci.yml)

GPL-3.0-only. See [LICENSE](LICENSE); the bundled Zig standard-library notice
is in [ZIG_LICENSE](ZIG_LICENSE).

A fast, static **subset of Git** (50 command families) written entirely in Zig
0.17.1. Runtime repository access, pack/delta handling, `commit-graph` walks,
smart HTTP(S), TLS, and working-tree changes use Zig and its standard library.
No Git subprocess, libgit2, libc, curl, or other runtime helper is used.

- **Supported & omitted Git features (with rationale):** [docs/FEATURES.md](docs/FEATURES.md)
- **Side-by-side benchmarks vs system Git (Top 10 monorepos):** [docs/BENCHMARKS.md](docs/BENCHMARKS.md)
- **Command contract & input bounds:** [docs/CONTRACT.md](docs/CONTRACT.md)
- **Coding standard & safety review:** [AGENTS.md](AGENTS.md), [docs/MISRA-REVIEW.md](docs/MISRA-REVIEW.md), [docs/VERIFICATION.md](docs/VERIFICATION.md)

![ugit vs System Git across Top 10 Largest Active Git Monorepos](docs/assets/top10_megarepos_speedup.svg)

## Quickstart

Install the latest verified static binary (`x86_64` or `armv7l`) into `~/.local/bin/ugit`:

```sh
set -e
case "$(uname -m)" in
  x86_64) target="x86_64-linux-musl" ;;
  armv7l) target="armv7-cortex-a7-linux-musleabihf" ;;
  *) echo "Unsupported architecture: $(uname -m)" >&2; exit 1 ;;
esac
tag="$(curl -fsSLI -o /dev/null -w '%{url_effective}' https://github.com/maci0/ugit/releases/latest | sed 's|.*/||')"
archive="ugit-${tag}-${target}.tar.gz"
base="https://github.com/maci0/ugit/releases/download/${tag}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
curl -fsSL -o "${tmp}/${archive}" "${base}/${archive}"
curl -fsSL -o "${tmp}/${archive}.sha256" "${base}/${archive}.sha256"
(cd "$tmp" && sha256sum -c "${archive}.sha256")
mkdir -p "${HOME}/.local/bin"
tar -xzf "${tmp}/${archive}" -C "${HOME}/.local/bin" --strip-components=1 bin/ugit
"${HOME}/.local/bin/ugit" --version
```

Make sure `~/.local/bin` is on your `PATH` (e.g. `export PATH="$HOME/.local/bin:$PATH"`).

## Build

```sh
zig build
zig build -Doptimize=small
zig build -Dtarget=arm-linux-musleabihf -Dcpu=cortex_a7 -Doptimize=small --prefix zig-out/arm
```

The executable is `zig-out/bin/ugit`. An updater invokes it with Git's argv,
for example:

```sh
ugit -C /path/to/repository fetch origin --prune --progress
ugit -C /path/to/repository describe --always --tags --long --dirty --abbrev=8
```

An isolated `git` symlink to `ugit` can provide the command name expected by
Moonraker/Phobos. Keep that directory separate from the system Git installation.
This project does not install that alias or change printer services.

## Verify

```sh
zig fmt --check build.zig tests.zig src
zig test tests.zig -target x86_64-linux-musl -Odebug
zig test tests.zig -target x86_64-linux-musl -Osafe
zig run -Odebug ../../misra-zig/tools/misra_lint.zig -- --root tests.zig build.zig tests.zig src/*.zig
zig build
python tests/conformance.py
```

The conformance test needs Python 3 and Git as an oracle and fixture server.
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
