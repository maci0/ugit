# ugit Benchmarks (Side-by-Side vs System Git)

All measurements compare static pure-Zig `ugit` (`ReleaseSmall`, zero libc, Zig 0.17.1, Linux x86-64, 2 vCPU) against system `git` on the same repository and warm page cache. Wall time, CPU time, and true child peak resident memory (`ru_maxrss`) are measured with a standalone C `wait4` harness (`.scratch/bench/vs_git/measure.c`, no parent-runtime RSS floor), alternating `ugit` and `git` after 1 warmup run.

---

## 1. Five Largest Active Open-Source Git Monorepos — Round 25 (`120/124` Wall Wins, `123/124` RSS Wins)

Combined scale: **5,510,378 commits**, **1,366,194 tracked files**, **7.48 GB** of local packs across 5 production repositories (`chromium/chromium` and `WebKit/WebKit` cloned via `--filter=tree:0 --single-branch --no-tags --no-checkout` + `read-tree HEAD` + `commit-graph write --reachable`; `NixOS/nixpkgs` via `--filter=tree:0 --single-branch` + full checkout; `torvalds/linux` and `llvm/llvm-project` via `--filter=blob:none` + full checkout).

| Repository | Commits | Tracked Files | Tags / Refs | Packs | Wall Wins vs `git` | Speedup Range | Peak RSS Wins | RSS Delta Range |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **`chromium/chromium`** | 1,904,542 | 526,711 | 0 / 3 | 55 (1.89 GB) | **24 / 24** | **1.02×–9.35×** | **24 / 24** | **-97.8% to 0.0%** |
| **`WebKit/WebKit`** | 331,347 | 489,703 | 0 / 3 | 56 (931 MB) | **25 / 25** | **1.04×–8.88×** | **25 / 25** | **-90.2% to 0.0%** |
| **`torvalds/linux`** | 1,510,518 | 97,402 | 957 / 960 | 9 (2.39 GB) | **25 / 25** | **1.19×–64.18×** | **25 / 25** | **-98.9% to 0.0%** |
| **`llvm/llvm-project`** | 616,251 | 195,933 | 333 / 2,232 | 6 (1.40 GB) | **23 / 25** | 0.91×–7.18× | **24 / 25** | -96.2% to +19.6% |
| **`NixOS/nixpkgs`** | 1,147,720 | 56,445 | 29 / 32 | 58 (869 MB) | **23 / 25** | 0.95×–6.93× | **25 / 25** | **-96.9% to 0.0%** |
| **Total (5 Mega-Repos)** | **5,510,378** | **1,366,194** | **1,319 / 3,230** | **184 (7.48 GB)** | **120 / 124 (96.8%)** | **0.91×–64.18×** | **123 / 124 (99.2%)** | **-98.9% to +19.6%** |

### Chromium (`1,904,542` commits, `526,711` files, 75 MB index, 55 packs) Highlights

| Command | `ugit` Wall | `git` Wall | Speed vs `git` | `ugit` Peak RSS | `git` Peak RSS | RSS vs `git` |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `status --porcelain -b` *(526K index, no-checkout)* | **419.33 ms** | 3,920.82 ms | **9.35×** | **116.81 MB** | 465.90 MB | **-74.9%** |
| `rev-list --max-count=500 --parents HEAD` | **1.33 ms** | 8.36 ms | **6.27×** | **1.88 MB** | 85.71 MB | **-97.8%** |
| `log --oneline -n 50` | **5.38 ms** | 13.42 ms | **2.50×** | **18.77 MB** | 88.07 MB | **-78.7%** |
| `diff --name-only HEAD~1..HEAD` | **4.45 ms** | 8.44 ms | **1.90×** | **3.19 MB** | 29.45 MB | **-89.2%** |
| `show HEAD` | **7.54 ms** | 12.69 ms | **1.68×** | **3.62 MB** | 43.89 MB | **-91.7%** |
| `ls-files` (526,711 files) | **159.03 ms** | 236.00 ms | **1.48×** | **75.56 MB** | 182.09 MB | **-58.5%** |
| `log --oneline -n 500` | **22.77 ms** | 33.54 ms | **1.47×** | **79.19 MB** | 178.86 MB | **-55.7%** |
| `diff HEAD~1..HEAD` | **7.48 ms** | 10.64 ms | **1.42×** | **3.69 MB** | 44.95 MB | **-91.8%** |
| `ls-tree -r --name-only HEAD` (526,711 files) | **371.19 ms** | 403.93 ms | **1.09×** | **46.04 MB** | 80.25 MB | **-42.6%** |

---

## 2. Full-History Linux Kernel (`torvalds/linux.git`) — Round 25 (`25/25` Wall Wins, `25/25` RSS Wins)

Repository scale: **1,510,518 commits**, **97,402 tracked files**, **957 tags**, **2.39 GB** of packs (including a **1.8 GB** `.pack` with a **236 MB** `.idx`).

| Command | `ugit` Wall | `git` Wall | Speed vs `git` | `ugit` Peak RSS | `git` Peak RSS | RSS vs `git` |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `show --stat --patch --no-color HEAD` | **13.54 ms** | 898.19 ms | **66.31×** | **3.08 MB** | 294.26 MB | **-99.0%** |
| `for-each-ref --sort=-committerdate refs/tags` | **3.64 ms** | 31.70 ms | **8.72×** | **1.81 MB** | 136.87 MB | **-98.7%** |
| `rev-list --max-count=500 --parents HEAD` | **1.50 ms** | 11.67 ms | **7.79×** | **1.62 MB** | 55.52 MB | **-97.1%** |
| `show-ref --tags` | **2.95 ms** | 19.71 ms | **6.67×** | **1.62 MB** | 136.09 MB | **-98.8%** |
| `cat-file -t HEAD` | **1.47 ms** | 4.60 ms | **3.14×** | **1.62 MB** | 2.43 MB | **-33.3%** |
| `merge-base HEAD~10 HEAD~50` | **3.18 ms** | 9.99 ms | **3.14×** | **15.51 MB** | 41.69 MB | **-62.8%** |
| `merge-base --is-ancestor HEAD~50 HEAD` | **2.25 ms** | 6.77 ms | **3.01×** | **7.54 MB** | 14.46 MB | **-47.8%** |
| `symbolic-ref HEAD` | **1.28 ms** | 3.71 ms | **2.90×** | **1.37 MB** | 1.38 MB | **-0.3%** |
| `rev-parse HEAD` | **1.43 ms** | 4.07 ms | **2.84×** | **1.37 MB** | 1.66 MB | **-17.2%** |
| `diff --raw --no-abbrev -z HEAD~1..HEAD` | **2.22 ms** | 6.07 ms | **2.73×** | **2.19 MB** | 6.16 MB | **-64.5%** |
| `diff --name-only HEAD~1..HEAD` | **2.42 ms** | 6.21 ms | **2.57×** | **2.31 MB** | 6.14 MB | **-62.4%** |
| `for-each-ref porcelain refs/heads refs/remotes` | **1.63 ms** | 3.99 ms | **2.44×** | **1.56 MB** | 1.80 MB | **-13.4%** |
| `log --oneline -n 50` | **5.15 ms** | 12.19 ms | **2.37×** | **10.29 MB** | 33.51 MB | **-69.3%** |
| `tag` (list all 957 kernel tags) | **2.65 ms** | 5.00 ms | **1.89×** | **1.62 MB** | 1.75 MB | **-7.6%** |
| `diff HEAD~1..HEAD` | **13.50 ms** | 25.20 ms | **1.87×** | **3.25 MB** | 11.68 MB | **-72.2%** |
| `rev-list --left-right --count HEAD~500...HEAD~1000` | **39.40 ms** | 72.37 ms | **1.84×** | **60.52 MB** | 98.32 MB | **-38.5%** |
| `ls-files` (97,402 files) | **21.86 ms** | 39.55 ms | **1.81×** | **11.37 MB** | 27.28 MB | **-58.3%** |
| `diff --shortstat HEAD~1..HEAD` | **13.55 ms** | 24.08 ms | **1.78×** | **3.25 MB** | 9.95 MB | **-67.3%** |
| `diff --numstat -z HEAD~1..HEAD` | **14.20 ms** | 22.99 ms | **1.62×** | **3.14 MB** | 9.93 MB | **-68.4%** |
| `ls-tree -r --name-only HEAD` (97,402 files) | **67.48 ms** | 105.37 ms | **1.56×** | **9.31 MB** | 216.06 MB | **-95.7%** |
| `log --oneline -n 500` | **24.28 ms** | 37.37 ms | **1.54×** | **47.58 MB** | 150.68 MB | **-68.4%** |
| `status --porcelain=v2 -b` (97,402 files) | **266.82 ms** | 401.75 ms | **1.51×** | **19.62 MB** | 27.51 MB | **-28.7%** |
| `status --porcelain -b` (97,402 files) | **272.50 ms** | 404.74 ms | **1.49×** | **19.62 MB** | 27.52 MB | **-28.7%** |
| `ls-tree -r -z --name-only HEAD` (97,402 files) | **70.53 ms** | 102.55 ms | **1.45×** | **12.25 MB** | 215.88 MB | **-94.3%** |
| `log -n 50 --raw -z (paseo)` | **34.85 ms** | 48.44 ms | **1.39×** | **16.29 MB** | 159.41 MB | **-89.8%** |

### Key Optimization Rounds (Rounds 20–25)
- **Round 25 (`Repo.zig`, `commands.zig`, `display.zig`)**: Prefix-filtered `refsWithPrefix` and `refsWithSymrefsFiltered` cut `llvm tag` from `4.88 ms` → **`1.91 ms`** (**2.37×** vs `git`, **-15.3%** RSS) and `linux for-each-ref porcelain` from `2.62 ms` → **`1.63 ms`** (**-13.4%** RSS). *(Reverted a concurrent 32 KB pack window / 8 MB cache experiment that regressed random-seek `ls-tree` on `llvm` and `nixpkgs`.)*
- **Round 24 (`c3fc84e`, `pack.zig`, `worktree.zig`)**: Discovered via Chromium (55 packs) / WebKit (56 packs) / Nixpkgs (58 packs) profiling — lowered `inline_index_max_bytes` from `2 MB` to `64 KB` with a `256 KB` total inline budget, widened `idx_page_slots` to `512`, added an MRU `last_hit_pack` hint in `pack.Cache.find`/`has`, and raised bounded index caps to `2M` entries / `256 MB` for Chromium's 526,711-file, 75 MB index. Cut Chromium `diff --name-only` from `54.59 ms (66.25 MB)` → **`4.45 ms (3.19 MB)`** (**12.3× faster, -95.2% RAM**) and `nixpkgs ls-tree` from `257.10 ms` → **`96.21 ms`**.
- **Round 23 (reverted)**: 3× manual literal unrolling in `zlib.zig` regressed `-Osmall` wall time (`ls-tree` `67.48 ms` → `72.55 ms`) due to code-size/register pressure and was reverted.
- **Round 22 (`2d023eb`, `zlib.zig`)**: 64-bit branchless `BitReader.refill` (`nbits |= 56`), bounds-hoisted `decodeHuffmanBlock` fast loop with `decodeFast` and 16-byte speculative copies, and 9-bit `DynLitTable` primary LUT cut `show HEAD` to **13.54 ms (66.31×)**, `diff HEAD~1..HEAD` to **13.50 ms (1.87×)**, and `log -n 50 --raw -z` to **34.85 ms (1.39×)**.
- **Round 21 (`ca72906`, `diff.zig`, `display.zig`)**: Commit-graph `u32`-indexed `logFast` walker + bounded 4 MB `TreeByteCache` with pinned-slot safety cut `log -n 50 --raw -z` Callgrind `Ir` by **-39.1%** (`150.97M` → `91.98M` before Round 22's `81.37M`) and `log --oneline -n 50` RSS by **-28.3%**.
- **Round 20 (`78af78e`, `worktree.zig`, `Repo.zig`, `diff.zig`, `display.zig`, `commands.zig`)**: Added `nul_terminated` to parallel `streamLsTree` (`ls-tree -r -z` `134.08 ms` → **`70.53 ms`**), preserved `packed-refs` `^<oid>` peeled tags (`for-each-ref --sort=-committerdate refs/tags` `44.21 ms` → **`3.64 ms`**, **12.1× faster**), SIMD identical-prefix entry fast-skip in `diffTreeObjectsImpl`, `writeCommitDiffFromData`, and zero-inflate `Repo.objectType` / `hasObject` for `cat-file`.

---

## 3. Packed Repository (`fixture_repo`: 200 commits, 150 files, 39 tags)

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

- **`x86_64-linux-musl` (`ReleaseSmall`)**: **1,543,632 bytes** (static pure-Zig binary, zero libc, zero shared libraries).
- **`arm-linux-musleabihf` (`-Dcpu=cortex_a7 -Doptimize=ReleaseSmall`)**: **1,676,560 bytes**, validated with `scripts/release.py:validate_elf(..., 'armv7')` (static, hard-float EABI, ARMv7; cross-compiled and ELF-validated on x86-64 host, not executed on physical printer board).
- **Profiling tooling**: Native wall/CPU/RSS via C `wait4` harness, instruction counts & SVG flamegraphs via `valgrind --tool=callgrind` (simulated `Ir`), syscall profiles via `strace -f -c`. Hardware PMU (`perf`) and eBPF (`bpftrace`/`BCC`) are not installed in this container VM.
- **Verification gates**: `zig fmt --check`, `zig test` (`-Odebug` & `-Osafe`, **63/63** tests with `std.testing.allocator` leak checking), `misra_lint` (**0** findings), `tests/conformance.py` (**271/271** byte-for-byte Git checks).

### Reproduction Commands

```bash
# Build ReleaseSmall
zig build -Doptimize=ReleaseSmall

# Run 5-mega-repo side-by-side benchmark vs system git
python3 .scratch/bench/bench_megarepos.py \
  --ugit zig-out/bin/ugit --runs 3 \
  --repo chromium=.scratch/repos/chromium \
  --repo webkit=.scratch/repos/webkit \
  --repo linux=.scratch/linux \
  --repo llvm=.scratch/repos/llvm-project \
  --repo nixpkgs=.scratch/repos/nixpkgs \
  --out .scratch/bench/vs_git/megarepos_final.json

# Run 1 -> 100B scaling microbenchmarks + Callgrind + SVG flamegraphs
python3 .scratch/bench/run_benchmarks.py --out .scratch/bench/round22
```
