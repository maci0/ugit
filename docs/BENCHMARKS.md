# ugit Benchmarks (Side-by-Side vs System Git)

All measurements compare static pure-Zig `ugit` (`ReleaseSmall`, zero libc, Zig 0.17.1, Linux x86-64) against system `git` on the same repository and warm page cache. Wall time, CPU time, and true child peak resident memory (`ru_maxrss`) are measured with a standalone C `wait4` harness (no parent-runtime RSS floor), alternating `ugit` and `git` across 5 runs per command after 1 warmup.

---

## 1. Full-History Linux Kernel (`torvalds/linux.git`) — Round 18 (17/17 Wall Wins, 17/17 RSS Wins)

Repository scale: **1,510,518 commits**, **97,402 tracked files**, **2.4 GB** of packs (including a **1.8 GB** `.pack` with a **236 MB** `.idx`, cloned via `git clone --filter=blob:none` with full 20-year commit/tree history and all 97,402 HEAD files checked out).

| Command | `ugit` Wall | `git` Wall | Speed vs `git` | `ugit` Peak RSS | `git` Peak RSS | RSS vs `git` |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `show --stat --patch --no-color HEAD` | **16.76 ms** | 866.74 ms | **51.72×** | **2.70 MB** | 292.49 MB | **-99.1%** |
| `show-ref --tags` | **2.87 ms** | 20.55 ms | **7.17×** | **1.61 MB** | 134.68 MB | **-98.8%** |
| `merge-base HEAD~10 HEAD~50` | **2.98 ms** | 9.31 ms | **3.12×** | **15.24 MB** | 37.87 MB | **-59.8%** |
| `rev-parse HEAD` | **1.35 ms** | 4.16 ms | **3.09×** | **1.24 MB** | 1.66 MB | **-25.2%** |
| `merge-base --is-ancestor HEAD~50 HEAD` | **2.29 ms** | 6.75 ms | **2.94×** | **7.42 MB** | 12.90 MB | **-42.5%** |
| `symbolic-ref HEAD` | **1.40 ms** | 4.00 ms | **2.86×** | **1.24 MB** | 1.38 MB | **-9.9%** |
| `cat-file -t HEAD` | **1.91 ms** | 4.53 ms | **2.37×** | **1.36 MB** | 2.32 MB | **-41.1%** |
| `diff --name-only HEAD~1..HEAD` | **2.71 ms** | 6.21 ms | **2.29×** | **1.88 MB** | 5.99 MB | **-68.6%** |
| `tag` (list all kernel tags) | **2.59 ms** | 4.83 ms | **1.86×** | **1.49 MB** | 1.75 MB | **-15.1%** |
| `log --oneline -n 50` | **5.79 ms** | 10.62 ms | **1.83×** | **10.11 MB** | 29.12 MB | **-65.3%** |
| `rev-list --left-right --count HEAD~500...HEAD~1000` | **42.47 ms** | 67.15 ms | **1.58×** | **54.77 MB** | 97.68 MB | **-43.9%** |
| `ls-files` (97,402 files) | **24.80 ms** | 38.70 ms | **1.56×** | **11.36 MB** | 27.32 MB | **-58.4%** |
| `diff HEAD~1..HEAD` | **16.91 ms** | 24.56 ms | **1.45×** | **2.83 MB** | 11.40 MB | **-75.2%** |
| `ls-tree -r --name-only HEAD` (97,402 files) | **72.51 ms** | 102.69 ms | **1.42×** | **8.99 MB** | 213.82 MB | **-95.8%** |
| `status --porcelain -b` (97,402 files) | **272.93 ms** | 386.88 ms | **1.42×** | **19.36 MB** | 27.52 MB | **-29.6%** |
| `diff --shortstat HEAD~1..HEAD` | **16.71 ms** | 22.86 ms | **1.37×** | **2.83 MB** | 9.79 MB | **-71.1%** |
| `log --oneline -n 500` | **28.40 ms** | 37.55 ms | **1.32×** | **42.82 MB** | 141.26 MB | **-69.7%** |

### Key Takeaways on the Linux Kernel
- **17/17 Linux kernel commands are faster in wall time than system `git`** (**1.32× to 51.72× faster**) and **17/17 use less peak RSS** (**-9.9% to -99.1% less RAM**).
- **Round 18**: Register-hoisted `BitReader` in `decodeHuffmanBlock` (`src/zlib.zig`) + 2-way `io.async` parallel top-level subtree streaming with per-worker `pack.Cache` in `streamLsTree` (`src/worktree.zig`) + compacted 24-byte `FastWalkNode` & single-probe `getOrPut` (`src/graph.zig`) flipped the last remaining command (`ls-tree -r HEAD`: `142.50 ms` → **72.51 ms**, **1.42× faster than `git`**, **-95.8% RAM** `8.99 MB` vs `213.82 MB`), while pushing `show HEAD` to **16.76 ms (51.72×)**, `log -n 500` to **28.40 ms (1.32×)**, `diff HEAD~1..HEAD` to **16.91 ms (1.45×)**, and `rev-list --left-right` to **42.47 ms (1.58×)**.
- **Round 17 (`8148912`)**: Single-pass fused `show --stat --patch` (`emitDiffStatAndPatch` in `src/diff.zig`), `hasObject(oid)` before loose writes + `fsync()` (`src/Repo.zig`), 1-walk `mergeBase` (`src/merge.zig`), SIMD `zlib.adler32Update` reuse (`src/Repo.zig`, `src/transport.zig`), and `indexBorrowed` + sorted `DirCache` staging (`src/stage.zig`).
- **Round 16 (`8c63b7e`)**: Direct Linux minimal-mask `std.os.linux.statx` + `iterateAssumeFirstIteration()` + suffix-only binary search + 2-way `io.async` work-stealing over largest-first top-level directories (`src/commands.zig`) cut `status --porcelain -b` from `599.92 ms` → **272.93 ms** (**1.42× faster than 20-thread `git`**, `-29.6%` RAM).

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
- **`arm-linux-musleabihf` (`-Dcpu=cortex_a7 -Doptimize=ReleaseSmall`)**: **1,496,984 bytes**, validated with `scripts/release.py:validate_elf(..., 'armv7')` (static, hard-float EABI, ARMv7).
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
  --linux-curr .scratch/bench/vs_git/linux_round18.json \
  --out .scratch/bench/performance_dashboard.html
```
