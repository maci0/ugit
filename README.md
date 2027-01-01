# ugit [![CI](https://github.com/maci0/ugit/actions/workflows/ci.yml/badge.svg)](https://github.com/maci0/ugit/actions/workflows/ci.yml)

ugit is a static Linux executable that implements a subset of Git in Zig.
It targets updaters, coding agents and CI working with SHA-1 repositories.
It reads and writes Git objects directly and uses smart HTTP(S) for public remotes.
It runs without Git subprocesses, libgit2, libc or curl.

## Try ugit

On Linux x86-64 or ARMv7 Cortex-A7, install the latest [release](https://github.com/maci0/ugit/releases).

```sh
curl -fsSL https://raw.githubusercontent.com/maci0/ugit/main/install.sh | sh
export PATH="$HOME/.local/bin:$PATH"
ugit --help
```

From an existing repository, inspect the working tree and list tracked files.

```sh
ugit status --porcelain
ugit ls-files
```

Use `ugit --schema` for the installed binary’s command list. This branch can
include features newer than the latest release. Check the
[compatibility overview](docs/FEATURES.md) before pointing an integration at ugit.

## Find your next step

| Task | Documentation |
| --- | --- |
| Choose a version or check for updates | [Install and update](docs/user/install.md) · [Release notes](docs/releases/README.md) |
| Check an invocation or resource limit | [Command contract](docs/CONTRACT.md) |
| Build from source or change a command | [Development](docs/development.md) · [Architecture](docs/architecture.md) |
| Verify a change | [Testing](docs/testing.md) · [Benchmarks](docs/BENCHMARKS.md) |

Browse [all documentation](docs/README.md) or [read it online](https://github.com/maci0/ugit/tree/main/docs) if you downloaded a binary archive.

## License

[GPL-3.0-only](LICENSE) · [Zig standard library license](ZIG_LICENSE)
