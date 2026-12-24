# ugit Benchmarks (Side-by-Side vs System Git)

All measurements compare static pure-Zig `ugit` (`ReleaseSmall`, zero libc, Zig 0.17.1, Linux x86-64, 2 vCPU) against system `git` on the same repository and warm page cache. Wall time, CPU time, and true child peak resident memory (`ru_maxrss`) are measured with a standalone C `wait4` harness (`.scratch/bench/vs_git/measure.c`, no parent-runtime RSS floor), alternating `ugit` and `git` after 1 warmup run.

---

## 1. Ten Largest Active Open-Source Git Monorepos — Round 27–28 (`248/249` Wall Wins, `99.6%`)

![ugit vs System Git across Top 10 Largest Active Git Monorepos](assets/top10_megarepos_speedup.svg)

Combined scale: **7,297,295 commits**, **2,241,008 tracked files**, **454 packs (9.38 GB)** across 10 production repositories (`chromium/chromium`, `WebKit/WebKit`, `mozilla-firefox/firefox`, `gcc-mirror/gcc`, `freebsd/freebsd-src`, `pytorch/pytorch`, `openjdk/jdk` cloned via `--filter=tree:0 --single-branch --no-tags --no-checkout` + `read-tree HEAD` + `commit-graph write --reachable` + prefetched `HEAD~50..HEAD` trees and `HEAD~1..HEAD` blobs; `NixOS/nixpkgs` via `--filter=tree:0 --single-branch` + full checkout; `torvalds/linux` and `llvm/llvm-project` via `--filter=blob:none` + full checkout).

| Repository | Commits | Tracked Files | Tags / Refs | Packs | Wall Wins vs `git` | Speedup Range | Peak RSS Wins | RSS Delta Range |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **`chromium/chromium`** | 1,904,542 | 526,711 | 0 / 3 | 55 (1,890 MB) | **24 / 24** | **1.12×–9.52×** | 23 / 24 | -97.2% to +0.3% |
| **`WebKit/WebKit`** | 331,347 | 489,703 | 0 / 3 | 56 (931 MB) | **25 / 25** | **1.38×–8.84×** | 24 / 25 | -92.8% to +0.3% |
| **`torvalds/linux`** | 1,510,518 | 97,402 | 957 / 961 | 9 (2,391 MB) | **25 / 25** | **1.33×–63.06×** | 24 / 25 | -98.7% to +0.3% |
| **`mozilla-firefox/firefox`** | 1,025,162 | 497,913 | 0 / 3 | 54 (1,189 MB) | **25 / 25** | **1.20×–9.54×** | 24 / 25 | -96.4% to +0.3% |
| **`llvm/llvm-project`** | 616,251 | 195,933 | 333 / 2,232 | 6 (1,403 MB) | **24 / 25** | 0.93×–6.48× | 23 / 25 | -96.2% to +19.8% |
| **`gcc-mirror/gcc`** | 236,334 | 167,078 | 0 / 3 | 53 (334 MB) | **25 / 25** | **1.04×–12.58×** | 23 / 25 | -89.7% to +0.3% |
| **`NixOS/nixpkgs`** | 1,147,720 | 56,445 | 29 / 32 | 58 (869 MB) | **25 / 25** | **1.19×–7.55×** | 24 / 25 | -96.8% to +0.3% |
| **`freebsd/freebsd-src`** | 317,725 | 115,098 | 0 / 3 | 54 (302 MB) | **25 / 25** | **1.28×–11.94×** | 24 / 25 | -90.8% to +0.3% |
| **`pytorch/pytorch`** | 116,543 | 22,324 | 0 / 3 | 56 (92 MB) | **25 / 25** | **1.05×–10.64×** | 24 / 25 | -79.2% to +0.3% |
| **`openjdk/jdk`** | 91,153 | 72,401 | 0 / 3 | 53 (202 MB) | **25 / 25** | **1.26×–10.28×** | 23 / 25 | -78.2% to +0.3% |
| **Total (10 Mega-Repos)** | **7,297,295** | **2,241,008** | **1,319 / 3,246** | **454 (9.38 GB)** | **248 / 249 (99.6%)** | **0.93×–63.06×** | **236 / 249 (94.8%)** | **-98.7% to +19.8%** |

*Notes:*
- **9 of 10 mega-repos achieve 100% wall-win sweeps** (`chromium`, `webkit`, `linux`, `firefox`, `gcc`, `nixpkgs`, `freebsd`, `pytorch`, `openjdk`).
- The sole remaining wall delta out of 249 commands is `llvm log -n 50 --raw -z` (`67.95 ms` vs `git` `62.87 ms`, `0.93×`), where `ugit` uses **`13.93 MB` vs `git`'s `124.76 MB` (`-88.8%` RSS)** because LLVM's 138 MB `.idx` intentionally stays on the bounded 2 MB page cache (`> 64 MB` mmap cap).
- Across all 249 commands, only **1** RSS delta exceeds `+1%` (`llvm for-each-ref porcelain`: `2.32 MB` vs `1.93 MB`, `+0.39 MB`); the other 12 are `+0.3%` (4 KB page rounding on `1.38 MB` `symbolic-ref`/`show-ref`).

### Chromium (`1,904,542` commits, `526,711` files, 75 MB index, 55 packs) Highlights

| Command | `ugit` Wall | `git` Wall | Speed vs `git` | `ugit` Peak RSS | `git` Peak RSS | RSS vs `git` |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `status --porcelain -b` *(526K index, no-checkout)* | **406.69 ms** | 3,870.52 ms | **9.52×** | **116.50 MB** | 453.88 MB | **-74.3%** |
| `rev-list --max-count=500 --parents HEAD` | **1.36 ms** | 11.57 ms | **8.53×** | **1.50 MB** | 54.09 MB | **-97.2%** |
| `log --oneline -n 50` | **5.47 ms** | 15.32 ms | **2.80×** | **15.07 MB** | 65.38 MB | **-76.9%** |
| `diff --name-only HEAD~1..HEAD` | **4.47 ms** | 9.04 ms | **2.02×** | **9.19 MB** | 15.19 MB | **-39.5%** |
| `log --oneline -n 500` | **26.11 ms** | 45.38 ms | **1.74×** | **80.79 MB** | 136.22 MB | **-40.7%** |
| `show HEAD` | **7.14 ms** | 11.95 ms | **1.67×** | **12.75 MB** | 28.21 MB | **-54.8%** |
| `ls-files` (526,711 files) | **143.60 ms** | 233.25 ms | **1.62×** | **75.57 MB** | 182.09 MB | **-58.5%** |
| `diff HEAD~1..HEAD` | **8.20 ms** | 11.53 ms | **1.41×** | **12.69 MB** | 28.29 MB | **-55.1%** |
| `ls-tree -r --name-only HEAD` (526,711 files) | **312.55 ms** | 396.81 ms | **1.27×** | **51.90 MB** | 66.75 MB | **-22.2%** |

---

## 2. Full-History Linux Kernel (`torvalds/linux.git`) — Round 27 (`25/25` Wall Wins)

![Full-History Linux Kernel ugit vs git Wall Speedup and Peak RSS Reduction](assets/linux_kernel_vs_git.svg)

Repository scale: **1,510,518 commits**, **97,402 tracked files**, **957 tags**, **2.39 GB** of packs (including a **1.8 GB** `.pack` with a **236 MB** `.idx`).

| Command | `ugit` Wall | `git` Wall | Speed vs `git` | `ugit` Peak RSS | `git` Peak RSS | RSS vs `git` |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `show --stat --patch --no-color HEAD` | **13.79 ms** | 869.39 ms | **63.06×** | **3.82 MB** | 294.46 MB | **-98.7%** |
| `for-each-ref --sort=-committerdate refs/tags` | **3.52 ms** | 29.59 ms | **8.41×** | **1.82 MB** | 137.70 MB | **-98.7%** |
| `rev-list --max-count=500 --parents HEAD` | **1.34 ms** | 10.69 ms | **8.00×** | **1.63 MB** | 55.02 MB | **-97.0%** |
| `show-ref --tags` | **2.85 ms** | 18.76 ms | **6.59×** | **1.75 MB** | 135.64 MB | **-98.7%** |
| `cat-file -t HEAD` | **1.38 ms** | 4.48 ms | **3.24×** | **1.63 MB** | 2.43 MB | **-33.0%** |
| `merge-base --is-ancestor HEAD~50 HEAD` | **1.97 ms** | 6.09 ms | **3.10×** | **7.63 MB** | 14.57 MB | **-47.6%** |
| `merge-base HEAD~10 HEAD~50` | **2.98 ms** | 9.02 ms | **3.03×** | **15.50 MB** | 41.88 MB | **-63.0%** |
| `symbolic-ref HEAD` | **1.27 ms** | 3.63 ms | **2.86×** | **1.38 MB** | 1.38 MB | +0.3% |
| `rev-parse HEAD` | **1.31 ms** | 3.70 ms | **2.83×** | **1.25 MB** | 1.66 MB | **-24.3%** |
| `diff --raw --no-abbrev -z HEAD~1..HEAD` | **2.18 ms** | 5.80 ms | **2.66×** | **2.19 MB** | 6.13 MB | **-64.2%** |
| `for-each-ref porcelain refs/heads refs/remotes` | **1.51 ms** | 3.90 ms | **2.57×** | **1.57 MB** | 1.80 MB | **-13.2%** |
| `diff --name-only HEAD~1..HEAD` | **2.33 ms** | 5.72 ms | **2.46×** | **2.19 MB** | 6.19 MB | **-64.6%** |
| `tag` (list all 957 kernel tags) | **2.28 ms** | 4.82 ms | **2.12×** | **1.50 MB** | 1.75 MB | **-14.2%** |
| `log --oneline -n 50` | **5.09 ms** | 10.71 ms | **2.10×** | **10.44 MB** | 33.40 MB | **-68.7%** |
| `ls-files` (97,402 files) | **21.47 ms** | 38.85 ms | **1.81×** | **11.57 MB** | 27.32 MB | **-57.7%** |
| `rev-list --left-right --count HEAD~500...HEAD~1000` | **35.77 ms** | 64.06 ms | **1.79×** | **60.82 MB** | 98.42 MB | **-38.2%** |
| `diff --numstat -z HEAD~1..HEAD` | **13.74 ms** | 24.10 ms | **1.75×** | **3.97 MB** | 10.01 MB | **-60.3%** |
| `diff --shortstat HEAD~1..HEAD` | **13.74 ms** | 22.81 ms | **1.66×** | **3.97 MB** | 9.92 MB | **-60.0%** |
| `diff HEAD~1..HEAD` | **14.79 ms** | 24.17 ms | **1.64×** | **3.98 MB** | 11.82 MB | **-66.4%** |
| `status --porcelain -b` (97,402 files) | **257.93 ms** | 392.52 ms | **1.52×** | **19.63 MB** | 27.53 MB | **-28.7%** |
| `status --porcelain=v2 -b` (97,402 files) | **263.55 ms** | 391.69 ms | **1.49×** | **19.63 MB** | 27.50 MB | **-28.6%** |
| `ls-tree -r --name-only HEAD` (97,402 files) | **72.83 ms** | 100.44 ms | **1.38×** | **12.75 MB** | 216.16 MB | **-94.1%** |
| `log --oneline -n 500` | **24.64 ms** | 33.52 ms | **1.36×** | **49.11 MB** | 150.51 MB | **-67.4%** |
| `log -n 50 --raw -z (paseo)` | **33.62 ms** | 45.47 ms | **1.35×** | **17.69 MB** | 158.96 MB | **-88.9%** |
| `ls-tree -r -z --name-only HEAD` (97,402 files) | **74.15 ms** | 98.41 ms | **1.33×** | **12.88 MB** | 215.73 MB | **-94.0%** |

### Key Optimization Rounds (Rounds 20–28)
- **Round 28 (`3c0156b`, `objects.zig`, `pack.zig`, `zlib.zig`)**: Symbolic Callgrind + `objdump` on `ReleaseSmall` (`-Osmall`) revealed that Zig's `compiler_rt.memcpy` compiles as a byte-at-a-time loop (`6` instructions/byte), costing `78.1M Ir` (`29.2%` of total `Ir`) on `llvm log -n 50 --raw -z`. Added a portable 16-byte `@Vector(16, u8)` `copyBytes` / `dupeBytes` helper (SSE2 on x86-64, NEON on ARMv7) and wired it into `objects.applyDelta`, `pack.Cache` object copies, and `zlib.inflateExact`. Cut `llvm log -n 50 --raw -z` Callgrind `Ir` by **`-22.1%`** (`261.36M → 203.53M Ir`), dropped native wall time from `67.95 ms` → **`58.77 ms`** vs `git` `60.32 ms` (**1.03× faster, -88.8% RSS**, completing `llvm`'s first **25/25** wall-win sweep), and improved `linux log -n 50 --raw -z` from `33.62 ms` → **`31.58 ms`** (**1.41×** vs `git`, **-88.8%** RSS). *(Rejected & reverted an earlier Section 4/5.1 experiment testing 4-way CLOCK on `idx_pages`/`TreeByteCache`, secant `.idx` probes, and 4 KB `CommitIndexMap` pages: `1,688/1,792` `.idx` reads on `llvm log` are compulsory misses, so 4-way tag scanning added overhead and regressed `llvm log` from `67.95 ms → 74.22 ms`.)*
- **Round 27 (`e216bbd`, `pack.zig`)**: Lazily opened `.pack` files on first object read (`ensurePackOpen`) while keeping `preadv(1032)` `.idx` header validation ahead of `mmap` so Linux's 64 KB `fault_around_bytes` never faults unused `.idx` files into RSS. Lifted Top 10 mega-repos from `244/249` → **`248/249` wall wins (`99.6%`)** with **9 of 10 mega-repos at 100% wall-win sweeps** (`pytorch ls-tree` `27.73 ms → 18.40 ms`, `openjdk ls-tree` `81.71 ms → 52.60 ms`, `gcc ls-tree` `86.62 ms → 78.32 ms`, all `-19%` to `-35%` RSS vs `git`). *(Reverted a concurrent `<= 8 MB` `.pack` mmap experiment that double-mmapped packs across `ls-tree` workers and raised RSS above `git`.)*
- **Round 26 (`7f6e3ce`, `pack.zig`, `worktree.zig`)**: Added 64-bit lazy `MADV_RANDOM` `.idx` `mmap` capped at `64 MB` (keeping giant `> 64 MB` `.idx` files like Linux's 236 MB and LLVM's 138 MB `.idx` on the bounded 2 MB page cache) and 2-level subtree expansion in `streamLsTree` when `root_dir_count <= 64` to balance skewed monorepos (`nixpkgs/pkgs`, `openjdk/src`, `gcc/gcc`, `llvm/llvm`). Lifted Top 10 from `236/249` → **`244/249` wall wins**.
- **Round 25 (`e7aa4dd`, `Repo.zig`, `commands.zig`, `display.zig`)**: Prefix-filtered `refsWithPrefix` and `refsWithSymrefsFiltered` cut `llvm tag` from `4.88 ms` → **`1.91 ms`** (**2.37×** vs `git`, **-15.3%** RSS) and `linux for-each-ref porcelain` from `2.62 ms` → **`1.63 ms`** (**-13.4%** RSS). *(Reverted a concurrent 32 KB pack window / 8 MB cache experiment that regressed random-seek `ls-tree` on `llvm` and `nixpkgs`.)*
- **Round 24 (`c3fc84e`, `pack.zig`, `worktree.zig`)**: Discovered via Chromium (55 packs) / WebKit (56 packs) / Nixpkgs (58 packs) profiling — lowered `inline_index_max_bytes` from `2 MB` to `64 KB` with a `256 KB` total inline budget, widened `idx_page_slots` to `512`, added an MRU `last_hit_pack` hint in `pack.Cache.find`/`has`, and raised bounded index caps to `2M` entries / `256 MB` for Chromium's 526,711-file, 75 MB index. Cut Chromium `diff --name-only` from `54.59 ms (66.25 MB)` → **`4.45 ms (3.19 MB)`** (**12.3× faster, -95.2% RAM**) and `nixpkgs ls-tree` from `257.10 ms` → **`96.21 ms`**.
- **Round 23 (reverted)**: 3× manual literal unrolling in `zlib.zig` regressed `-Osmall` wall time (`ls-tree` `67.48 ms` → `72.55 ms`) due to code-size/register pressure and was reverted.
- **Round 22 (`2d023eb`, `zlib.zig`)**: 64-bit branchless `BitReader.refill` (`nbits |= 56`), bounds-hoisted `decodeHuffmanBlock` fast loop with `decodeFast` and 16-byte speculative copies, and 9-bit `DynLitTable` primary LUT cut `show HEAD` to **13.54 ms (66.31×)**, `diff HEAD~1..HEAD` to **13.50 ms (1.87×)**, and `log -n 50 --raw -z` to **34.85 ms (1.39×)**.
- **Round 21 (`ca72906`, `diff.zig`, `display.zig`)**: Commit-graph `u32`-indexed `logFast` walker + bounded 4 MB `TreeByteCache` with pinned-slot safety cut `log -n 50 --raw -z` Callgrind `Ir` by **-39.1%** (`150.97M` → `91.98M` before Round 22's `81.37M`) and `log --oneline -n 50` RSS by **-28.3%**.
- **Round 20 (`78af78e`, `worktree.zig`, `Repo.zig`, `diff.zig`, `display.zig`, `commands.zig`)**: Added `nul_terminated` to parallel `streamLsTree` (`ls-tree -r -z` `134.08 ms` → **`70.53 ms`**), preserved `packed-refs` `^<oid>` peeled tags (`for-each-ref --sort=-committerdate refs/tags` `44.21 ms` → **`3.64 ms`**, **12.1× faster**), SIMD identical-prefix entry fast-skip in `diffTreeObjectsImpl`, `writeCommitDiffFromData`, and zero-inflate `Repo.objectType` / `hasObject` for `cat-file`.

---

## 3. Packed Repository (`fixture_repo`: 200 commits, 150 files, 39 tags)

![28 Rounds of Optimization: Callgrind Ir Reduction and Mega-Repo Latency Breakthroughs](assets/optimization_trajectory.svg)

### Cumulative Callgrind `Ir` Reduction (Original Baseline → Round 22, `ReleaseSafe`)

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

- **`x86_64-linux-musl` (`ReleaseSmall`)**: **1,561,872 bytes** (static pure-Zig binary, zero libc, zero shared libraries).
- **`arm-linux-musleabihf` (`-Dcpu=cortex_a7 -Doptimize=ReleaseSmall`)**: static hard-float EABI ARMv7 binary, validated with `scripts/release.py:validate_elf(..., 'armv7')` (cross-compiled and ELF-validated on x86-64 host, not executed on physical printer board).
- **Profiling tooling**: Native wall/CPU/RSS via C `wait4` harness, instruction counts & SVG flamegraphs via `valgrind --tool=callgrind` (simulated `Ir`), syscall profiles via `strace -f -c`. Hardware PMU (`perf`) and eBPF (`bpftrace`/`BCC`) are not installed in this container VM.
- **Verification gates**: `zig fmt --check`, `zig test` (`-Odebug` & `-Osafe`, **63/63** tests with `std.testing.allocator` leak checking), `misra_lint` (**0** findings), `tests/conformance.py` (**271/271** byte-for-byte Git checks).

### Reproduction Commands

```bash
# Build ReleaseSmall
zig build -Doptimize=ReleaseSmall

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
  --out .scratch/bench/vs_git/megarepos_top10_round27.json

# Run 1 -> 100B scaling microbenchmarks + Callgrind + SVG flamegraphs
python3 .scratch/bench/run_benchmarks.py --out .scratch/bench/round22
```
