# Automatic garbage collection

See the [command contract](../CONTRACT.md#maintenance) for the trigger,
batch limits and retention policy. [Command dispatch](../../src/commands.zig)
reads the threshold. [Transport](../../src/transport.zig) selects objects and
writes the pack using [repository I/O](../../src/Repo.zig).

## Scan loose objects

With a spare CPU and at least 128 object directories, GC can scan in two threads when the first eight directories contain at least 128 loose objects. It can use four readers when the sample contains at least 512 objects and three spare CPUs are available. With gc.auto of at least 262144, a sample of at least 6144 objects and seven spare CPUs, it can use eight readers. It combines the results in directory order.

## Choose a pack representation

Long runs of sampled patterns up to 32 KiB can be compressed. Blobs of at least 1 KiB with a long uniform run and short surrounding data can also use run compression. For objects of at least 4 KiB, GC also probes repeat distances of 2, 4, 8, 16, 32, and 64 bytes.

For objects from 512 through 4095 bytes, GC can probe one equal-sized base from a separate 256-slot table with two full hash keys per slot and use an aligned delta up to one eighth of the object size. Objects from 4 KiB through 63 MiB with nearly identical contents and up to 512 KiB of size difference can use a single delta against one of the eight most recent eligible stored entries or an older base found by a bounded content lookup in the same batch.

If compact deltas fail and both edge lookups select the same equal-sized base, GC can retry aligned edits with a limit of one third of the object size or 1 MiB, whichever is smaller. The prefix and suffix lookup tables each retain two candidates per slot and check the full hash before comparing bytes. For base and target objects up to 63 MiB, GC can also locate matching spans after multiple insertions or deletions using an 8 KiB index of sampled 32-byte sections.

## Schedule reads

On x86-64, GC can start up to five per-object workers (fifteen for batches above 128 objects whose first loose file is at most 4 KiB and expands to at least 128 KiB, or twenty-three with at least twenty-four available CPUs and a declared first-object size of at most 256 KiB) before packing when no packs exist or the pack filter rules out duplicates for at least the first two objects.

Small batches can also qualify based on the declared size in a loose object header. For larger batches, GC can promote 64–128 KiB loose files to per-object workers when the declared size is at least 25% larger than the file. Loose files from 128 bytes up to 64 KiB can also qualify if their declared size is at least 128 KiB. Batches of three through sixteen objects can qualify based on the size of the second or third object when earlier objects are small and another object follows. GC can also start per-object workers after reading a verified object of at least 2 MiB, even in batches with possible duplicates. In that case each worker group stops before the first object that the pack filter cannot rule out. If bulk prefetch is active, GC switches only when the next loose object also qualifies for per-object prefetch.

Large batches can prefetch groups of 32 loose objects with a 256 KiB per-object read limit plus room for the loose header, including when a pack filter covering up to 4,194,304 packed objects can rule out most duplicates.

## Check existing packs

For batches of 2–1024 objects and fewer than eight packs, GC can look up just the batch OIDs in the pack indexes to identify objects it can safely prefetch. For batches of 1025 or more objects and fewer than eight packs, GC can build a filter when the existing packs contain at most 65,536 objects in total. The filter uses at most 2 MiB for catalogs of up to 2,097,152 objects and 4 MiB for larger catalogs.

On x86-64, batches with at most 16 primary packs and at least 512 possible duplicates covering at least half the batch (rounded down) can use up to three additional verification workers. With up to 16 primary packs, GC also permits parallel verification when a filter identifies at least 16 possible duplicates and the first matching pack’s average object size suggests at least 8 MiB of verification work. For a bit filter, GC checks up to eight candidate IDs against the pack indexes to find a matching pack for this estimate. GC divides these batches by the number of possible duplicates per verifier. Each verifier has a separate pack cache. Each verified duplicate is skipped during packing. Misses and failed checks follow the serial path before cleanup.

With more than 16 primary packs, at most 262144 packed objects, and at least 512 loose objects, x86-64 GC can group duplicate checks by likely pack using up to 1 MiB of lookup hints. Hints only select the first pack to search. GC checks the full object ID and searches remaining packs on a miss.

When verifying duplicates across up to 16 primary packs, each verifier divides an 8 MiB read-ahead budget equally among the packs and reads each pack that fits its share into a single window. Once all pack sizes are known, larger packs also qualify if the combined size fits the budget.

## Publish and clean up

Cleanup can use two threads for at least 256 objects and three for at least 1024 when spare CPUs and distinct object directories are available. All cleanup workers finish before the GC lock is released.

[Compare GC builds](../testing.md#compare-gc-builds) with disposable repositories.
