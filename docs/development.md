# Develop ugit

Use Zig 0.17.1, the version pinned by [CI](../.github/workflows/ci.yml).
Run commands from the repository root.

## Build and inspect the CLI

```sh
zig build
zig-out/bin/ugit --version
zig-out/bin/ugit --schema
```

The [build](../build.zig) defaults to stripped ReleaseFast. Use
`zig build -Doptimize=debug` for debugging. Other values are `safe`, `small` and `fast`.

## Cross-compile for ARM

```sh
zig build -Dtarget=arm-linux-musleabihf -Dcpu=cortex_a7 --prefix zig-out/arm
```

This produces `zig-out/arm/bin/ugit`. Cross-compilation does not validate
runtime behavior or memory use on a printer.

## Change a command

1. Check the [source pins and accepted forms](CONTRACT.md) and [project rules](../AGENTS.md).
2. Reproduce the exact arguments in a disposable fixture. Compare exit status,
   stdout, stderr and repository state with Git.
3. Follow the [command path](architecture.md) to update parsing and execution.
   Keep unsupported arguments explicit and update the contract with any new limits.
4. Add regression coverage and run the [verification steps](testing.md).
