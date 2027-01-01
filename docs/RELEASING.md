# Releasing ugit

## Check the archives locally

Run the [project checks](testing.md) first. Use a committed HEAD and a fresh bundle directory.

```sh
python3 -m unittest discover -s tests/release -v
shellcheck scripts/setup-zig.sh
python3 scripts/release.py build x86_64 --output .scratch/bundle
python3 scripts/release.py build armv7 --output .scratch/bundle
python3 scripts/release.py verify .scratch/bundle
python3 scripts/release.py extract-native .scratch/bundle --output .scratch/smoke/bin/ugit
python3 tests/conformance.py --binary .scratch/smoke/bin/ugit
```

Only the x86-64 binary runs in the smoke test. The ARM binary is cross-compiled and ELF-checked.

## Publish a version

1. Bump `build.zig.zon` & `src/update.zig` (`current_version`); add `docs/releases/v<version>.md` and link it from the [release index](releases/README.md).
2. Push to `main`, wait for CI, push annotated tag matching package version: `git tag -a vX.Y.Z -m 'ugit vX.Y.Z' && git push origin vX.Y.Z`.

Tag CI repeats all checks, requires commit on `origin/main`, drafts release, revalidates downloaded assets/checksums, and publishes (reruns resume drafts; published releases are verified without replacing assets; write perms on publish job only; no PR credentials; 14-day artifact retention; ships archives, `.sha256`, `SHA256SUMS`, GitHub source).

## CI and archive contents

CI pins Zig 0.17.1 (checksum), Actions (commit), and `misra-zig`. Pushes to `main`, PRs, `v*` tags, and manual runs check fmt, ShellCheck, release tests, MISRA, unit+conformance (`debug`/`safe`/`fast`), building static `fast` targets: `x86_64-linux-musl` (baseline), `arm-linux-musleabihf` (Cortex-A7 hard-float).

`scripts/release.py` verifies ELF class/arch/ABI/phdrs, static linking (no dynamic segment/loader), deterministic tar metadata, GPL/Zig notices, `BUILD.json` (version, commit, compiler, target, CPU; matching commit across matrix), `.sha256`/`SHA256SUMS`; CI runs conformance on the extracted x86-64 binary.
