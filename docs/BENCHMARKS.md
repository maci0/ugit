# ugit Benchmarks (Side-by-Side vs System Git)

All measurements compare static pure-Zig `ugit` (`ReleaseSmall`, zero libc, Zig 0.17.1, Linux x86-64) against system `git` on the same repository and warm page cache. Wall time, CPU time, and true child peak resident memory (`ru_maxrss`) are measured with a standalone C `wait4` harness (no parent-runtime RSS floor), alternating `ugit` and `git` across 5 runs per command after 1 warmup.

---

## 1. Full-History Linux Kernel (`torvalds/linux.git`) — Round 19 (17/17 Wall Wins, 17/17 RSS Wins)

Repository scale: **1,510,518 commits**, **97,402 tracked files**, **2.4 GB** of packs (including a **1.8 GB** `.pack` with a **236 MB** `.idx`, cloned via `git clone --filter=blob:none` with full 20-year commit/tree history and all 97,402 HEAD files checked out).

| Command | `ugit` Wall | `git` Wall | Speed vs `git` | `ugit` Peak RSS | `git` Peak RSS | RSS vs `git` |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `show --stat --patch --no-color HEAD` | **17.20 ms** | 876.14 ms | **50.92×** | **2.70 MB** | 292.62 MB | **-99.1%** |
| `show-ref --tags` | **2.57 ms** | 19.72 ms | **7.67×** | **1.61 MB** | 135.12 MB | **-98.8%** |
| `rev-parse HEAD` | **1.22 ms** | 4.07 ms | **3.35×** | **1.24 MB** | 1.66 MB | **-25.2%** |
| `merge-base HEAD~10 HEAD~50` | **2.90 ms** | 9.51 ms | **3.28×** | **15.29 MB** | 40.95 MB | **-62.7%** |
| `symbolic-ref HEAD` | **1.17 ms** | 3.83 ms | **3.27×** | **1.24 MB** | 1.38 MB | **-9.9%** |
| `merge-base --is-ancestor HEAD~50 HEAD` | **2.04 ms** | 6.45 ms | **3.17×** | **7.42 MB** | 14.51 MB | **-48.9%** |
| `cat-file -t HEAD` | **1.73 ms** | 4.64 ms | **2.69×** | **1.36 MB** | 2.38 MB | **-42.8%** |
| `diff --name-only HEAD~1..HEAD` | **2.76 ms** | 6.43 ms | **2.32×** | **1.86 MB** | 6.16 MB | **-69.8%** |
| `tag` (list all kernel tags) | **2.35 ms** | 4.82 ms | **2.05×** | **1.49 MB** | 1.75 MB | **-15.1%** |
| `ls-files` (97,402 files) | **20.07 ms** | 38.20 ms | **1.90×** | **11.36 MB** | 27.32 MB | **-58.4%** |
| `log --oneline -n 50` | **6.32 ms** | 11.35 ms | **1.80×** | **14.29 MB** | 33.11 MB | **-56.8%** |
| `rev-list --left-right --count HEAD~500...HEAD~1000` | **40.82 ms** | 73.49 ms | **1.80×** | **59.95 MB** | 97.74 MB | **-38.7%** |
| `status --porcelain -b` (97,402 files) | **267.35 ms** | 387.30 ms | **1.45×** | **19.49 MB** | 27.53 MB | **-29.2%** |
| `diff HEAD~1..HEAD` | **16.95 ms** | 24.23 ms | **1.43×** | **2.93 MB** | 11.74 MB | **-75.0%** |
| `ls-tree -r --name-only HEAD` (97,402 files) | **78.09 ms** | 109.86 ms | **1.41×** | **8.99 MB** | 214.09 MB | **-95.8%** |
| `diff --shortstat HEAD~1..HEAD` | **16.65 ms** | 23.04 ms | **1.38×** | **2.81 MB** | 9.94 MB | **-71.7%** |
| `log --oneline -n 500` | **28.56 ms** | 35.63 ms | **1.25×** | **50.38 MB** | 149.09 MB | **-66.2%** |

### Key Takeaways on the Linux Kernel
- **17/17 Linux kernel commands are faster in wall time than system `git`** (**1.25× to 50.92× faster**) and **17/17 use less peak RSS** (**-9.9% to -99.1% less RAM**).
- **Round 19**: 16-byte SIMD `validPath` & `pathNeedsQuote` (`src/worktree.zig`), 16-byte SIMD common suffix scan in `trimCommonBytes` (`src/diff.zig`), hole-based `heapPush`/`heapPop` + lazy 2-level direct-indexed `CommitIndexMap` (`src/graph.zig`), and direct `(mtime_sec, mtime_nsec)` comparison in `FastStat` (`src/commands.zig`) pushed `ls-files` to **20.07 ms (1.90×)**, `status --porcelain -b` to **267.35 ms (1.45×)**, and `rev-list --left-right` to **40.82 ms (1.80×)**.
- **Round 18 (`d477651`)**: Register-hoisted `BitReader` in `decodeHuffmanBlock` (`src/zlib.zig`) + 2-way `io.async` parallel top-level subtree streaming with per-worker `pack.Cache` in `streamLsTree` (`src/worktree.zig`) + 24-byte `FastWalkNode` (`src/graph.zig`) achieved the first 17/17 wall + 17/17 RSS sweep (`ls-tree -r HEAD`: `142.50 ms` → **78.09 ms**, `-95.8%` RAM).
- **Round 17 (`8148912`)**: Single-pass fused `show --stat --patch` (`emitDiffStatAndPatch` in `src/diff.zig`), `hasObject(oid)` before loose writes + `fsync()` (`src/Repo.zig`), 1-walk `mergeBase` (`src/merge.zig`), SIMD `zlib.adler32Update` reuse (`src/Repo.zig`, `src/transport.zig`), and `indexBorrowed` + sorted `DirCache` staging (`src/stage.zig`).
- **Round 16 (`8c63b7e`)**: Direct Linux minimal-mask `std.os.linux.statx` + `iterateAssumeFirstIteration()` + suffix-only binary search + 2-way `io.async` work-stealing over largest-first top-level directories (`src/commands.zig`).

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
- **`arm-linux-musleabihf` (`-Dcpu=cortex_a7 -Doptimize=ReleaseSmall`)**: **1,500,792 bytes**, validated with `scripts/release.py:validate_elf(..., 'armv7')` (static, hard-float EABI, ARMv7).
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
  --linux-curr .scratch/bench/vs_git/linux_round19.json \
  --out .scratch/bench/performance_dashboard.html
```
