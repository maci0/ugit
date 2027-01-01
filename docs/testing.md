# Testing ugit

Run these checks from the repository root after [setting up Zig](development.md).
Use a clean shell without inherited `GIT_*` overrides. You need Python 3,
system Git as the comparison oracle, and permission to bind a localhost HTTP server.

## Get the pinned checker

Run this once in a fresh checkout. The revision matches the [coding standard](../AGENTS.md).

```sh
mkdir -p .scratch
git clone https://github.com/maci0/misra-zig .scratch/misra-zig && git -C .scratch/misra-zig checkout 0f1747715d55ba9fbeb5d40e622f6fd9fd521e96
```

## Check a change

```sh
zig fmt --check build.zig build.zig.zon tests.zig src
zig test tests.zig -target x86_64-linux-musl -Odebug
zig test tests.zig -target x86_64-linux-musl -Osafe
zig run -Odebug .scratch/misra-zig/tools/misra_lint.zig -- --root tests.zig build.zig tests.zig src/*.zig
zig build
python tests/conformance.py
```

The [test root](../tests.zig) imports Zig modules for unit tests.
The [conformance suite](../tests/conformance.py) runs the built executable
against disposable repositories under `.scratch`. Keep mutation tests there.
To check a different build, pass `--binary path/to/ugit` to the suite.

For Python changes, run `uvx ty check` with the changed paths.
See the [initial MISRA review](MISRA-REVIEW.md) for its scope and
[release checks](RELEASING.md) for archive validation.

## Compare GC builds

Use two builds that implement `gc --auto`. The [benchmark](../scripts/bench_gc.py)
times all passes needed to pack the fixture and checks the resulting object IDs
with Git outside the timed region.

```sh
python scripts/bench_gc.py /path/to/baseline/ugit zig-out/bin/ugit --case tiny --runs 5
```

Omit `--case tiny` for all fixtures. On Linux, `--cpus 3` restricts both builds
to the same three available CPUs. Compare wall time, CPU time and pack size
together. [Historical benchmarks](BENCHMARKS.md) cover different workloads.
