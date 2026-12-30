# ugit [![CI](https://github.com/maci0/ugit/actions/workflows/ci.yml/badge.svg)](https://github.com/maci0/ugit/actions/workflows/ci.yml)

GPL-3.0-only ([LICENSE](LICENSE); Zig std: [ZIG_LICENSE](ZIG_LICENSE)). Static pure-Zig 0.17.1 **Git subset** (54 commands: 50 Git + `help`, `schema`, `update`, `upgrade`): pack/delta, `commit-graph`, smart HTTP(S)/TLS, Linux `FICLONE` reflinks, worktrees. Zero subprocesses, libgit2, libc, or curl.

[Features](docs/FEATURES.md) · [Benchmarks](docs/BENCHMARKS.md) · [Contract](docs/CONTRACT.md) · [Standard](AGENTS.md) · [MISRA](docs/MISRA-REVIEW.md) · [Releasing](docs/RELEASING.md)

![ugit vs System Git (Top 10 Monorepos)](docs/assets/top10_megarepos_speedup.svg)

## Quickstart & Build

```sh
curl -fsSL https://raw.githubusercontent.com/maci0/ugit/main/install.sh | sh  # x86_64/armv7l -> ~/.local/bin/ugit (UGIT_INSTALL_DIR; UGIT_VERSION defaults to latest)
ugit --help            # usage & supported commands (unsupported exit 128)
ugit --schema          # JSON command schema
ugit update [--check]  # or: ugit upgrade (verifies .sha256)
zig build              # stripped ReleaseFast -> zig-out/bin/ugit (-Doptimize=debug|safe|small|fast)
zig build -Dtarget=arm-linux-musleabihf -Dcpu=cortex_a7 --prefix zig-out/arm
```

Accepts Git argv (`ugit -C <repo> ...`); for Moonraker/Phobos, symlink `git -> ugit` in an isolated dir outside system Git (not installed by ugit). Targets public HTTP(S) SHA-1 updater repos with default text behavior; not installed or RAM-profiled on printers (review [CONTRACT.md](docs/CONTRACT.md) bounds first).

## Verify

```sh
git clone https://github.com/maci0/misra-zig .scratch/misra-zig && git -C .scratch/misra-zig checkout 0f1747715d55ba9fbeb5d40e622f6fd9fd521e96
zig fmt --check build.zig build.zig.zon tests.zig src
zig test tests.zig -target x86_64-linux-musl -Odebug && zig test tests.zig -target x86_64-linux-musl -Osafe
zig run -Odebug .scratch/misra-zig/tools/misra_lint.zig -- --root tests.zig build.zig tests.zig src/*.zig
zig build && python tests/conformance.py  # Python 3 + Git oracle; unset GIT_*; localhost HTTP + .scratch
```

Static x86-64/ARM Cortex-A7 archives are on [GitHub Releases](https://github.com/maci0/ugit/releases) (check `SHA256SUMS` before extracting; see [RELEASING.md](docs/RELEASING.md)).
