# ugit Benchmarks (Side-by-Side vs System Git)

All measurements compare static pure-Zig `ugit v0.6.10` (default stripped `ReleaseFast`, zero libc, Zig 0.17.1, Linux x86-64, 2 vCPU) against system `git` on the same repository and warm page cache. Wall time, CPU time, and true child peak resident memory (`ru_maxrss`) are measured with a standalone C `wait4` harness (`.scratch/bench/vs_git/measure.c`, no parent-runtime RSS floor), alternating `ugit` and `git` after 1 warmup run.

---

## 1. Ten Largest Active Open-Source Git Monorepos — v0.6.10 (`250/250` Wall Wins, `100.0%`)

![ugit vs System Git across Top 10 Largest Active Git Monorepos](assets/top10_megarepos_speedup.svg)

Combined scale: **7,297,295 commits**, **2,241,008 tracked files**, **9.38 GB** of packs across 10 production repositories (`chromium/chromium`, `WebKit/WebKit`, `mozilla-firefox/firefox`, `gcc-mirror/gcc`, `freebsd/freebsd-src`, `pytorch/pytorch`, `openjdk/jdk` cloned via `--filter=tree:0 --single-branch --no-tags --no-checkout` + `read-tree HEAD` + `commit-graph write --reachable` + prefetched `HEAD~50..HEAD` trees and `HEAD~1..HEAD` blobs; `NixOS/nixpkgs` via `--filter=tree:0 --single-branch` + full checkout; `torvalds/linux` and `llvm/llvm-project` via `--filter=blob:none` + full checkout).

| Repository | Commits | Tracked Files | Tags / Refs | Packs (MB) | Wall Wins vs `git` | Speedup Range | Peak RSS Wins | RSS Delta Range |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **`chromium/chromium`** | 1,904,542 | 526,711 | 0 / 3 | 1,889.9 | **25 / 25** | **1.20×–33.74×** | 21 / 25 | -99.0% to +19.9% |
| **`WebKit/WebKit`** | 331,347 | 489,703 | 0 / 3 | 930.6 | **25 / 25** | **1.94×–33.53×** | 22 / 25 | -99.0% to +19.9% |
| **`torvalds/linux`** | 1,510,518 | 97,402 | 957 / 961 | 2,391.1 | **25 / 25** | **1.79×–93.83×** | 24 / 25 | -98.6% to +14.9% |
| **`mozilla-firefox/firefox`** | 1,025,162 | 497,913 | 0 / 3 | 1,189.0 | **25 / 25** | **1.69×–35.99×** | 21 / 25 | -99.0% to +19.9% |
| **`llvm/llvm-project`** | 616,251 | 195,933 | 333 / 2,232 | 1,403.1 | **25 / 25** | **1.26×–9.50×** | 24 / 25 | -97.0% to +39.6% |
| **`gcc-mirror/gcc`** | 236,334 | 167,078 | 0 / 3 | 333.5 | **25 / 25** | **1.48×–34.58×** | 20 / 25 | -96.2% to +19.9% |
| **`NixOS/nixpkgs`** | 1,147,720 | 56,445 | 29 / 32 | 869.4 | **25 / 25** | **1.29×–10.45×** | 24 / 25 | -97.3% to +19.9% |
| **`freebsd/freebsd-src`** | 317,725 | 115,098 | 0 / 3 | 302.2 | **25 / 25** | **1.17×–36.70×** | 22 / 25 | -94.8% to +19.9% |
| **`pytorch/pytorch`** | 116,543 | 22,324 | 0 / 3 | 92.3 | **25 / 25** | **1.32×–29.94×** | 20 / 25 | -86.7% to +19.9% |
| **`openjdk/jdk`** | 91,153 | 72,401 | 0 / 3 | 201.5 | **25 / 25** | **1.26×–33.23×** | 16 / 25 | -93.4% to +35.8% |
| **Total (10 Mega-Repos)** | **7,297,295** | **2,241,008** | **1,319 / 3,246** | **9,602.6** | **250 / 250 (100.0%)** | **1.17×–93.83×** | **214 / 250 (85.6%)** | **-99.0% to +39.6%** |

*Notes:*
- **10 of 10 mega-repos achieve 100% wall-win sweeps** (`250/250`), with a minimum speedup of **`1.17×`** (`freebsd log -n 50 --raw -z`) and a maximum of **`93.83×`** (`linux show HEAD`).
- Streaming `ls-files` cuts Peak RSS by **`-99.0%`** on Chromium/WebKit/Firefox (`1.77 MB` vs `git` `182.09 MB`) while running **7.24× faster**.
- Positive RSS deltas on trivial commands (`1.52–1.95 MB` vs `1.50–1.62 MB`) reflect the slightly larger `ReleaseFast` static binary text mapping (`3.1 MB`) versus `ReleaseSmall` (`1.6 MB`).

### Chromium (`1,904,542` commits, `526,711` files, 75 MB index) Highlights

| Command | `ugit` Wall | `git` Wall | Speed vs `git` | `ugit` Peak RSS | `git` Peak RSS | RSS vs `git` |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `status --porcelain -b` *(526K index, no-checkout)* | **115.10 ms** | 3,883.27 ms | **33.74×** | **119.18 MB** | 453.85 MB | **-73.7%** |
| `status --porcelain=v2 -b` *(526K index, no-checkout)* | **126.18 ms** | 4,037.48 ms | **32.00×** | **119.18 MB** | 454.26 MB | **-73.8%** |
| `rev-list --max-count=500 --parents HEAD` | **1.15 ms** | 17.80 ms | **15.55×** | **1.39 MB** | 54.50 MB | **-97.5%** |
| `merge-base HEAD~10 HEAD~50` | **1.05 ms** | 7.97 ms | **7.59×** | **1.20 MB** | 17.89 MB | **-93.3%** |
| `ls-files` (526,711 files) | **32.40 ms** | 234.44 ms | **7.24×** | **1.77 MB** | 182.09 MB | **-99.0%** |
| `merge-base --is-ancestor HEAD~50 HEAD` | **1.23 ms** | 8.64 ms | **7.04×** | **1.20 MB** | 17.99 MB | **-93.3%** |
| `cat-file -t HEAD` | **1.05 ms** | 6.64 ms | **6.34×** | **1.20 MB** | 8.39 MB | **-85.7%** |
| `rev-parse HEAD` | **0.92 ms** | 4.57 ms | **4.96×** | **1.20 MB** | 1.50 MB | **-19.8%** |
| `symbolic-ref HEAD` | **0.95 ms** | 4.18 ms | **4.40×** | **1.27 MB** | 1.38 MB | **-8.0%** |
| `tag` | **1.46 ms** | 5.95 ms | **4.08×** | **1.52 MB** | 1.62 MB | **-6.7%** |

---

## 2. Full-History Linux Kernel (`torvalds/linux.git`) — v0.6.10 (`25/25` Wall Wins)

![Full-History Linux Kernel ugit vs git Wall Speedup and Peak RSS Reduction](assets/linux_kernel_vs_git.svg)

Repository scale: **1,510,518 commits**, **97,402 tracked files**, **957 tags**, **2.39 GB** of packs (including a **1.8 GB** `.pack` with a **236 MB** `.idx`).

| Command | `ugit` Wall | `git` Wall | Speed vs `git` | `ugit` Peak RSS | `git` Peak RSS | RSS vs `git` |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `show HEAD` | **9.63 ms** | 903.76 ms | **93.83×** | **4.21 MB** | 293.91 MB | **-98.6%** |
| `for-each-ref --sort=-committerdate refs/tags` | **1.82 ms** | 30.96 ms | **17.02×** | **2.14 MB** | 137.16 MB | **-98.4%** |
| `show-ref --tags` | **1.48 ms** | 19.37 ms | **13.06×** | **1.89 MB** | 136.27 MB | **-98.6%** |
| `rev-list --max-count=500 --parents HEAD` | **0.94 ms** | 11.14 ms | **11.92×** | **1.39 MB** | 55.66 MB | **-97.5%** |
| `merge-base HEAD~10 HEAD~50` | **1.16 ms** | 9.70 ms | **8.35×** | **1.20 MB** | 42.27 MB | **-97.2%** |
| `ls-files` (97,402 files) | **5.47 ms** | 39.58 ms | **7.24×** | **1.77 MB** | 27.32 MB | **-93.5%** |
| `merge-base --is-ancestor HEAD~50 HEAD` | **1.18 ms** | 6.62 ms | **5.59×** | **1.20 MB** | 14.37 MB | **-91.6%** |
| `cat-file -t HEAD` | **0.98 ms** | 4.95 ms | **5.04×** | **1.20 MB** | 2.41 MB | **-50.2%** |
| `rev-parse HEAD` | **0.90 ms** | 3.99 ms | **4.44×** | **1.20 MB** | 1.66 MB | **-27.4%** |
| `symbolic-ref HEAD` | **0.90 ms** | 3.92 ms | **4.36×** | **1.27 MB** | 1.38 MB | **-8.0%** |
| `tag` (list all 957 kernel tags) | **1.19 ms** | 4.90 ms | **4.11×** | **1.64 MB** | 1.75 MB | **-6.2%** |
| `log --oneline -n 50` | **3.98 ms** | 13.96 ms | **3.50×** | **2.89 MB** | 33.47 MB | **-91.3%** |
| `for-each-ref porcelain refs/heads refs/remotes` | **1.36 ms** | 4.30 ms | **3.16×** | **2.07 MB** | 1.80 MB | +14.9% |
| `diff --raw --no-abbrev -z HEAD~1..HEAD` | **2.13 ms** | 6.55 ms | **3.07×** | **2.27 MB** | 6.14 MB | **-63.0%** |
| `diff --name-only HEAD~1..HEAD` | **2.05 ms** | 6.23 ms | **3.04×** | **2.27 MB** | 6.03 MB | **-62.4%** |
| `diff HEAD~1..HEAD` | **8.28 ms** | 25.18 ms | **3.04×** | **4.76 MB** | 11.77 MB | **-59.6%** |
| `log --oneline -n 500` | **13.85 ms** | 36.80 ms | **2.66×** | **6.14 MB** | 150.14 MB | **-95.9%** |
| `diff --numstat -z HEAD~1..HEAD` | **9.44 ms** | 23.31 ms | **2.47×** | **4.04 MB** | 9.82 MB | **-58.9%** |
| `rev-list --left-right --count HEAD~500...HEAD~1000` | **26.00 ms** | 63.42 ms | **2.44×** | **55.97 MB** | 98.35 MB | **-43.1%** |
| `diff --shortstat HEAD~1..HEAD` | **10.01 ms** | 24.07 ms | **2.40×** | **4.73 MB** | 9.88 MB | **-52.1%** |
| `log -n 50 --raw -z (paseo)` | **21.39 ms** | 46.05 ms | **2.15×** | **10.02 MB** | 158.91 MB | **-93.7%** |
| `status --porcelain=v2 -b` (97,402 files) | **205.74 ms** | 428.59 ms | **2.08×** | **20.23 MB** | 27.53 MB | **-26.5%** |
| `ls-tree -r --name-only HEAD` (97,402 files) | **55.67 ms** | 115.61 ms | **2.08×** | **13.58 MB** | 215.81 MB | **-93.7%** |
| `status --porcelain -b` (97,402 files) | **211.49 ms** | 432.76 ms | **2.05×** | **20.23 MB** | 27.51 MB | **-26.4%** |
| `ls-tree -r -z --name-only HEAD` (97,402 files) | **54.86 ms** | 98.36 ms | **1.79×** | **13.71 MB** | 216.04 MB | **-93.7%** |

---

## 3. CPU Instruction Reduction Trajectory (Baseline → v0.6.10)

![Evidence-Backed CPU Instruction Reductions Baseline to v0.6.10](assets/optimization_trajectory.svg)

### Linux 9-Workload Callgrind `Ir` Reduction (`v0.6.6` `-Osmall` → `v0.6.7+` `-Ofast`)

| Workload (Linux 1.51M Commits) | `v0.6.6` `-Osmall` `Ir` | `v0.6.7+` `-Osmall` `Ir` | `v0.6.7+` `-Ofast` `Ir` | Total `Ir` Cut |
| --- | ---: | ---: | ---: | ---: |
| `describe --tags --always --long` | 21,628,824 | 13,519,275 | **8,081,376** | **-62.6%** |
| `log -n 10 -- Makefile` | 25,311,855 | 15,044,502 | **9,788,577** | **-61.3%** |
| `ls-tree -r HEAD` | 372,466,109 | 191,528,637 | **163,159,730** | **-56.2%** |
| `for-each-ref --sort=-creatordate refs/tags` | 54,972,684 | 38,255,910 | **24,203,512** | **-56.0%** |
| `log --oneline -n 500` | 49,455,771 | 28,951,501 | **22,359,559** | **-54.8%** |
| `rev-list --tags --max-count=1` | 5,882,381 | 5,867,419 | **2,734,485** | **-53.5%** |
| `merge-base --is-ancestor v6.0 HEAD` | 3,586,124 | 3,569,470 | **1,986,846** | **-44.6%** |
| `ls-files` | 27,341,812 | 22,500,976 | **21,330,498** | **-22.0%** |
| `diff HEAD~1..HEAD` | 30,481,813 | 31,057,497 | **26,117,026** | **-14.3%** |
| **Total (9 workloads)** | **591,127,373** | **350,295,187** | **279,761,609** | **-52.7%** |

### Key Optimization Milestones (`v0.6.5`–`v0.6.10`)
- **`v0.6.10`**: Linux `FICLONE` (`0x40049409`) copy-on-write reflink copies in `copyFileReflink`, `worktree add` (skipping blob decompression and data-block writes for unchanged verified regular files on Btrfs/XFS/bcachefs), and cross-device `mv`.
- **`v0.6.8`**: Defaulted both local `zig build` and official static Linux release archives (`x86_64` and `armv7`) to stripped `ReleaseFast`.
- **`v0.6.7`**: Cut total Linux Callgrind `Ir` by **−52.7%** (**−311.4M instructions**) via `zlib.inflatePrefix` + 7-bit `PrefixLitTable`, zero-allocation `Repo.objectPrefix` peeks for `log --oneline` and `for-each-ref --sort=-creatordate`, dynamic `table_mask` + `bitrev8` LUT + sparse Pass 1/Pass 2 in `buildTwoLevelTable`, branchless `refillFast()` mid-path in `decodeHuffmanBlock`, 16-byte SIMD `formatOidInto`, direct in-buffer `ls-tree` formatting, and combined signed-range SIMD `validateAndCheckQuoteImpl`.
- **`v0.6.6`**: Annotated-tag commit-graph peeling (`lookupCommitGraphIndex`), zero-allocation `firstParentSpineReaches` probe (`merge-base --is-ancestor v6.0 HEAD`: `2,311 ms → 8.71 ms`, **265× faster**; `merge-base v6.0 HEAD`: **46× vs `git`**), `Chain.treeOidAt` + TREESAME simplification + raw literal tree lookup (`log -n 10 -- Makefile`: `114.4 ms → 14.4 ms`), and fast `for-each-ref --sort=-creatordate` (`16,423 ms → 18.2 ms`, **904× faster**).
- **`v0.6.5`**: Commit-graph `describeCommitGraph` fast path, `indexRootTreeOid` O(1) clean `diff --cached`, 2-thread `TrackedScanner` cached-`dirfd` `statx` scanner, 2-thread parallel `diff`/`logFast`, and balanced Sample-PGO tooling (`scripts/pgo.py`).

### Cumulative Callgrind `Ir` Reduction on Packed Fixture (`fixture_repo`: 200 commits, 150 files, 39 tags)

| Command (`ReleaseSafe`) | Baseline `Ir` | Round 17 `Ir` | Round 22 `Ir` | Total `Ir` Reduction | Total `Ir` Speedup |
| --- | ---: | ---: | ---: | ---: | ---: |
| `describe --always --tags --long --dirty` | 59,030,987,337 | 3,412,607 | **3,394,073** | **-99.99%** | **17,392×** |
| `for-each-ref ... refs/tags` | 24,232,133,766 | 1,696,704 | **1,727,779** | **-99.99%** | **14,025×** |
| `fsck --full` | 19,082,664,745 | 33,378,635 | **33,580,793** | **-99.82%** | **568×** |
| `log HEAD~50..HEAD ...` | 745,060,370 | 2,116,321 | **2,081,230** | **-99.72%** | **358×** |
| `status --porcelain -b` | 73,776,265 | 726,943 | **712,353** | **-99.03%** | **103.6×** |
| `diff --no-color HEAD~1..HEAD` | *(added R4)* | 460,073 | **379,183** | *-79.7% vs R4* | *4.92× vs R4* |
| `show --stat --patch ... HEAD` | *(added R4)* | 447,947 | **402,387** | *-78.6% vs R4* | *4.66× vs R4* |
| `blame -L 1,20 HEAD -- <file>` | *(added R4)* | 3,094,927 | **3,144,624** | *-28.1% vs R4* | *1.39× vs R4* |

---

## 4. Target Binary Sizes, Tooling Notes & Verification

- **`x86_64-linux-musl` (default stripped `ReleaseFast`)**: **~3.1 MB** (static pure-Zig binary, zero libc, zero shared libraries).
- **`arm-linux-musleabihf` (`-Dcpu=cortex_a7`, default stripped `ReleaseFast`)**: **~3.5 MB** (static hard-float EABI ARMv7 binary, validated with `scripts/release.py:validate_elf(..., 'armv7')`; cross-compiled and ELF-validated on x86-64 host, not executed on physical printer board).
- **Profiling tooling**: Native wall/CPU/RSS via C `wait4` harness, instruction counts & SVG flamegraphs via `valgrind --tool=callgrind` (simulated `Ir`), syscall profiles via `strace -f -c`, and disassembly via `objdump -d`. Hardware PMU (`perf`) and eBPF (`bpftrace`/`BCC`) are not installed in this container VM.
- **Verification gates**: `zig fmt --check`, `zig test` (`-Odebug`, `-Osafe`, `-Ofast`, **78/78** tests with `std.testing.allocator` leak checking), `misra_lint` (**0** findings), `tests/conformance.py` (**467/467** byte-for-byte Git checks), `tests/release` (**16/16** tests).

### Reproduction Commands

```bash
# Build default stripped ReleaseFast binary
zig build

# Run Top 10 mega-repo side-by-side benchmark vs system git
python3 .scratch/bench/bench_megarepos.py \
  --ugit zig-out/bin/ugit --runs 3 \
  --repo chromium=.scratch/repos/chromium \
  --repo webkit=.scratch/repos/webkit \
  --repo linux=.scratch/linux \
  --repo firefox=.scratch/repos/firefox \
  --repo llvm=.scratch/repos/llvm-project \
  --repo gcc=.scratch/repos/gcc \
  --repo nixpkgs=.scratch/repos/nixpkgs \
  --repo freebsd=.scratch/repos/freebsd \
  --repo pytorch=.scratch/repos/pytorch \
  --repo openjdk=.scratch/repos/openjdk \
  --out .scratch/bench/vs_git/megarepos_top10_v0610.json

# Regenerate all SVG charts in docs/assets/
python3 scripts/gen_benchmark_charts.py \
  --input .scratch/bench/vs_git/megarepos_top10_v0610.json \
  --version v0.6.10
```
