# Releasing ugit

CI pins Zig 0.17.1 (checksum), Actions (commit), and `misra-zig`. Pushes to `main`, PRs, `v*` tags, and manual runs check fmt, ShellCheck, release tests, MISRA, unit+conformance (`debug`/`safe`/`fast`), building static `fast` targets: `x86_64-linux-musl` (baseline), `arm-linux-musleabihf` (Cortex-A7 hard-float).

`scripts/release.py` verifies ELF class/arch/ABI/phdrs, static linking (no dynamic segment/loader), deterministic tar metadata, GPL/Zig notices, `BUILD.json` (version, commit, compiler, target, CPU; matching commit across matrix), `.sha256`/`SHA256SUMS`; CI runs conformance on the extracted x86-64 binary.

1. Bump `build.zig.zon` & `src/update.zig` (`current_version`); add `docs/releases/v<version>.md`.
2. Push to `main`, wait for CI, push annotated tag matching package version: `git tag -a vX.Y.Z -m 'ugit vX.Y.Z' && git push origin vX.Y.Z`.

Tag CI repeats all checks, requires commit on `origin/main`, drafts release, revalidates downloaded assets/checksums, and publishes (reruns resume drafts; published releases are verified without replacing assets; write perms on publish job only; no PR credentials; 14-day artifact retention; ships archives, `.sha256`, `SHA256SUMS`, GitHub source).

Local: `python3 -m unittest discover -s tests/release -v`; `zig fmt --check build.zig build.zig.zon tests.zig src`; `shellcheck scripts/setup-zig.sh`; `scripts/release.py build {x86_64,armv7} --output .scratch/bundle`; `scripts/release.py verify .scratch/bundle`; `scripts/release.py extract-native .scratch/bundle --output .scratch/smoke/bin/ugit`; `tests/conformance.py --binary .scratch/smoke/bin/ugit`. Needs committed HEAD; ARM cross-built & ELF-checked only.
