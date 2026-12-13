# ugit Benchmarks (Side-by-Side vs System Git)

All measurements compare static pure-Zig `ugit` (`ReleaseSmall`, zero libc, Zig 0.17.1, Linux x86-64) against system `git` on the same repository and warm page cache. Wall time, CPU time, and true child peak resident memory (`ru_maxrss`) are measured with a standalone C `wait4` harness (no parent-runtime RSS floor), alternating `ugit` and `git` across 5 runs per command after 1 warmup.

---

## 1. Full-History Linux Kernel (`torvalds/linux.git`) — Round 17 (`8148912`)

Repository scale: **1,510,518 commits**, **97,402 tracked files**, **2.4 GB** of packs (including a **1.8 GB** `.pack` with a **236 MB** `.idx`, cloned via `git clone --filter=blob:none` with full 20-year commit/tree history and all 97,402 HEAD files checked out).

| Command | `ugit` Wall | `git` Wall | Speed vs `git` | `ugit` Peak RSS | `git` Peak RSS | RSS vs `git` |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `show --stat --patch --no-color HEAD` | **18.49 ms** | 886.37 ms | **47.94×** | **2.70 MB** | 294.24 MB | **-99.1%** |
| `show-ref --tags` | **2.89 ms** | 23.19 ms | **8.01×** | **1.61 MB** | 135.91 MB | **-98.8%** |
| `rev-parse HEAD` | **1.25 ms** | 4.01 ms | **3.21×** | **1.23 MB** | 1.66 MB | **-25.5%** |
| `merge-base --is-ancestor HEAD~50 HEAD` | **2.21 ms** | 7.03 ms | **3.19×** | **7.48 MB** | 14.54 MB | **-48.5%** |
| `merge-base HEAD~10 HEAD~50` | **3.11 ms** | 9.89 ms | **3.18×** | **15.48 MB** | 41.42 MB | **-62.6%** |
| `symbolic-ref HEAD` | **1.37 ms** | 4.12 ms | **3.00×** | **1.23 MB** | 1.38 MB | **-10.2%** |
| `cat-file -t HEAD` | **1.74 ms** | 4.78 ms | **2.74×** | **1.36 MB** | 2.48 MB | **-45.1%** |
| `diff --name-only HEAD~1..HEAD` | **2.75 ms** | 6.39 ms | **2.33×** | **1.86 MB** | 6.13 MB | **-69.7%** |
| `tag` (list all kernel tags) | **2.54 ms** | 4.94 ms | **1.94×** | **1.48 MB** | 1.75 MB | **-15.2%** |
| `log --oneline -n 50` | **7.00 ms** | 12.45 ms | **1.78×** | **14.36 MB** | 33.22 MB | **-56.8%** |
| `rev-list --left-right --count HEAD~500...HEAD~1000` | **45.02 ms** | 67.31 ms | **1.50×** | **55.92 MB** | 98.43 MB | **-43.2%** |
| `status --porcelain -b` (97,402 files) | **278.00 ms** | 402.74 ms | **1.45×** | **19.48 MB** | 27.53 MB | **-29.2%** |
| `diff HEAD~1..HEAD` | **18.52 ms** | 25.65 ms | **1.39×** | **2.95 MB** | 11.69 MB | **-74.8%** |
| `ls-files` (97,402 files) | **32.63 ms** | 42.63 ms | **1.31×** | **11.36 MB** | 27.32 MB | **-58.4%** |
| `diff --shortstat HEAD~1..HEAD` | **18.10 ms** | 23.64 ms | **1.31×** | **2.81 MB** | 9.91 MB | **-71.6%** |
| `log --oneline -n 500` | **33.10 ms** | 40.09 ms | **1.21×** | **50.66 MB** | 150.26 MB | **-66.3%** |
| `ls-tree -r --name-only HEAD` (97,402 files) | 142.50 ms | 110.14 ms | 0.77× | **3.86 MB** | 215.83 MB | **-98.2%** |

### Key Takeaways on the Linux Kernel
- **16/17 Linux kernel commands are faster in wall time than system `git`** (up to **47.94× faster**) and **17/17 use less peak RSS** (**-10.2% to -99.1% less RAM**).
- **Round 17 (`8148912`)**: Single-pass fused `show --stat --patch` (`emitDiffStatAndPatch` in `src/diff.zig`) cut `show HEAD` from `31.81 ms` → **18.49 ms** (**47.94× faster than `git`**, `-99.1%` RAM); `Repo.storeObjectWithOid` checks `hasObject(oid)` before loose writes + `fsync()`; `merge`/`replayLinear` collapse 3 graph walks into 1 `mergeBase`; SIMD `zlib.adler32Update` replaces scalar Adler-32 loops in `Repo.zig` and `transport.zig`.
- **Round 16 (`8c63b7e`)**: Direct Linux minimal-mask `std.os.linux.statx` + `iterateAssumeFirstIteration()` + suffix-only binary search + 2-way `io.async` work-stealing over largest-first top-level directories (`src/commands.zig`) cut `status --porcelain -b` from `599.92 ms` → **278.00 ms** (**1.45× faster than 20-thread `git`**, `-29.2%` RAM) and `ls-files` to **32.63 ms** (**1.31× faster than `git`**, `-58.4%` RAM).
- **Rounds 8–14**: Uniform SHA-1 interpolation search + zero-syscall same-page bracketing (`src/pack.zig`), bounded read-only `MemoryMap` with 32 MiB ARMv7 cap (`src/commit_graph.zig`), byte-level common prefix/suffix trimming (`src/diff.zig`), LUT path quoting + `prefix_needs_quote` (`src/worktree.zig`), unrolled FIPS 180-4 SHA-1 (`src/sha1.zig`), and 16-byte SIMD Adler-32 + 8-bit `DynLitTable` + chunked LZ77 (`src/zlib.zig`).
- **`ls-tree -r` trade-off**: Streams 6,337 trees through a bounded 128 KiB window (`3.86 MB` RSS vs `git`'s `215.83 MB`, **56× less RAM**), keeping embedded ARMv7 Cortex-A7 memory usage strictly bounded.

---

## 2. Packed Repository (`fixture_repo`: 200 commits, 150 files, 39 tags)

### Cumulative Callgrind `Ir` Reduction (Original Baseline → Round 17, `ReleaseSafe`)

| Command (`ReleaseSafe`) | Baseline `Ir` | Round 4 `Ir` | Round 17 `Ir` | Total `Ir` Reduction | Total `Ir` Speedup |
| --- | ---: | ---: | ---: | ---: | ---: |
| `describe --always --tags --long --dirty` | 59,030,987,337 | 11,848,655 | **3,412,607** | **-99.99%** | **17,298×** |
| `for-each-ref ... refs/tags` | 24,232,133,766 | 9,667,089 | **1,696,704** | **-99.99%** | **14,282×** |
| `fsck --full` | 19,082,664,745 | 36,563,988 | **33,378,635** | **-99.83%** | **572×** |
| `log HEAD~50..HEAD ...` | 745,060,370 | 2,742,859 | **2,116,321** | **-99.72%** | **352×** |
| `status --porcelain -b` | 73,776,265 | 2,706,867 | **726,943** | **-99.01%** | **101.5×** |
| `diff --no-color HEAD~1..HEAD` | *(added R4)* | 1,863,757 | **460,073** | *-75.3% vs R4* | *4.05× vs R4* |
| `show --stat --patch ... HEAD` | *(added R4)* | 1,876,753 | **447,947** | *-76.1% vs R4* | *4.19× vs R4* |
| `blame -L 1,20 HEAD -- <file>` | *(added R4)* | 4,372,918 | **3,094,927** | *-29.2% vs R4* | *1.41× vs R4* |

---

## 3. Target Binary Sizes & Verification

- **`x86_64-linux-musl` (`ReleaseSmall`)**: static pure-Zig binary, zero libc, zero external shared libraries.
- **`arm-linux-musleabihf` (`-Dcpu=cortex_a7 -Doptimize=ReleaseSmall`)**: **1,491,288 bytes**, validated with `scripts/release.py:validate_elf(..., 'armv7')` (static, hard-float EABI, ARMv7).
- **Verification gates**: `zig fmt --check`, `zig test` (`-Odebug` & `-Osafe`, 62/62 tests with `std.testing.allocator` leak checking), `misra_lint` (0 findings), `tests/conformance.py` (229/229 checks in both `ReleaseSafe` and `ReleaseSmall`).

### Reproduction Commands

```bash
# Build ReleaseSmall
zig build -Doptimize=ReleaseSmall

# Run 1 -> 100B scaling microbenchmarks + Callgrind + SVG flamegraphs
python3 .scratch/bench/run_benchmarks.py --out .scratch/bench/round17

# Regenerate self-contained offline interactive HTML/SVG charts from saved JSON
python3 .scratch/bench/gen_charts.py \
  --baseline .scratch/bench/baseline \
  --current .scratch/bench/round17 \
  --linux-prev .scratch/bench/vs_git/linux_round8.json \
  --linux-curr .scratch/bench/vs_git/linux_round17.json \
  --out .scratch/bench/performance_dashboard.html
```
