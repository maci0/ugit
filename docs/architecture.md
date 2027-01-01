# How ugit runs a command

[main.zig](../src/main.zig) sets up allocation, I/O and process exit handling.
[cli.zig](../src/cli.zig) parses the invocation, including global options such as
`-C` and `-c`. [commands.zig](../src/commands.zig) dispatches the operation.
Repository commands use [Repo.zig](../src/Repo.zig) for discovery, file access
and object lookup. The executable update path lives in [update.zig](../src/update.zig).

## Where to look

| Question | Start here |
| --- | --- |
| How are objects identified and decoded? | [Objects](../src/objects.zig), [SHA-1](../src/sha1.zig), [zlib](../src/zlib.zig), [packs](../src/pack.zig) |
| How does history traversal work? | [Graph](../src/graph.zig), [commit graph](../src/commit_graph.zig) |
| Which files appear in a comparison? | [Diff](../src/diff.zig), [ignore rules](../src/ignore.zig), [sparse checkout](../src/sparse.zig) |
| What changes the index or working tree? | [Worktree](../src/worktree.zig), [staging](../src/stage.zig), [mutations](../src/mutate.zig), [merge](../src/merge.zig) |
| How do linked worktrees share repository data? | [Worktree management](../src/worktrees.zig), [repository access](../src/Repo.zig) |
| How are packs exchanged or created locally? | [Transport](../src/transport.zig), [automatic GC](subsystems/gc.md) |

## Safety boundaries

Treat command arguments, repository files and remote data as untrusted.
Keep path checks in place before modifying descendants. A failed operation
can leave working files partially changed. The [contract](CONTRACT.md#formats-safety--bounds)
defines the limits and recovery constraints. Use Git only in [tests](testing.md).
