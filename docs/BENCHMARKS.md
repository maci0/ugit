# ugit Benchmarks (Side-by-Side vs System Git)

All measurements compare static pure-Zig `ugit` (`ReleaseSmall`, zero libc, Zig 0.17.1, Linux x86-64, 2 vCPU) against system `git` on the same repository and warm page cache. Wall time, CPU time, and true child peak resident memory (`ru_maxrss`) are measured with a standalone C `wait4` harness (`.scratch/bench/vs_git/measure.c`, no parent-runtime RSS floor), alternating `ugit` and `git` after 1 warmup run.

---

## 1. Ten Largest Active Open-Source Git Monorepos — v0.6.0 (`249/249` Wall Wins, `100.0%`)

![ugit vs System Git across Top 10 Largest Active Git Monorepos](assets/top10_megarepos_speedup.svg)

Combined scale: **7,297,295 commits**, **2,241,008 tracked files**, **454 packs (9.38 GB)** across 10 production repositories (`chromium/chromium`, `WebKit/WebKit`, `mozilla-firefox/firefox`, `gcc-mirror/gcc`, `freebsd/freebsd-src`, `pytorch/pytorch`, `openjdk/jdk` cloned via `--filter=tree:0 --single-branch --no-tags --no-checkout` + `read-tree HEAD` + `commit-graph write --reachable` + prefetched `HEAD~50..HEAD` trees and `HEAD~1..HEAD` blobs; `NixOS/nixpkgs` via `--filter=tree:0 --single-branch` + full checkout; `torvalds/linux` and `llvm/llvm-project` via `--filter=blob:none` + full checkout).

| Repository | Commits | Tracked Files | Tags / Refs | Packs | Wall Wins vs `git` | Speedup Range | Peak RSS Wins | RSS Delta Range |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **`chromium/chromium`** | 1,904,542 | 526,711 | 0 / 3 | 55 (1,890 MB) | **24 / 24** | **1.43×–26.57×** | 23 / 24 | -99.1% to +7.5% |
| **`WebKit/WebKit`** | 331,347 | 489,703 | 0 / 3 | 56 (931 MB) | **25 / 25** | **1.74×–26.70×** | 24 / 25 | -99.1% to +7.5% |
| **`torvalds/linux`** | 1,510,518 | 97,402 | 957 / 961 | 9 (2,391 MB) | **25 / 25** | **1.50×–71.75×** | 24 / 25 | -98.7% to +6.5% |
| **`mozilla-firefox/firefox`** | 1,025,162 | 497,913 | 0 / 3 | 54 (1,189 MB) | **25 / 25** | **1.66×–27.28×** | 24 / 25 | -99.1% to +7.5% |
| **`llvm/llvm-project`** | 616,251 | 195,933 | 333 / 2,232 | 6 (1,403 MB) | **25 / 25** | **1.07×–6.62×** | 24 / 25 | -97.3% to +28.7% |
| **`gcc-mirror/gcc`** | 236,334 | 167,078 | 0 / 3 | 53 (334 MB) | **25 / 25** | **1.41×–28.98×** | 22 / 25 | -96.6% to +7.5% |
| **`NixOS/nixpkgs`** | 1,147,720 | 56,445 | 29 / 32 | 58 (869 MB) | **25 / 25** | **1.31×–7.60×** | **25 / 25** | **-97.4% to -0.7%** |
| **`freebsd/freebsd-src`** | 317,725 | 115,098 | 0 / 3 | 54 (302 MB) | **25 / 25** | **1.43×–27.97×** | 24 / 25 | -95.2% to +7.5% |
| **`pytorch/pytorch`** | 116,543 | 22,324 | 0 / 3 | 56 (92 MB) | **25 / 25** | **1.37×–23.20×** | 24 / 25 | -87.6% to +7.5% |
| **`openjdk/jdk`** | 91,153 | 72,401 | 0 / 3 | 53 (202 MB) | **25 / 25** | **1.67×–25.80×** | 20 / 25 | -94.0% to +7.5% |
| **Total (10 Mega-Repos)** | **7,297,295** | **2,241,008** | **1,319 / 3,246** | **454 (9.38 GB)** | **249 / 249 (100.0%)** | **1.07×–71.75×** | **234 / 249 (94.0%)** | **-99.1% to +28.7%** |

*Notes:*
- **10 of 10 mega-repos achieve 100% wall-win sweeps** (`249/249`), with a minimum speedup of **`1.07×`** (`llvm for-each-ref porcelain`) and a maximum of **`71.75×`** (`linux show HEAD`).
- Streaming `ls-files` cuts Peak RSS by **`-99.1%`** on Chromium/WebKit/Firefox (`1.61 MB` vs `git` `182 MB`).
- Small positive RSS deltas (`+7.5%`, ~0.11 MB) occur only on trivial `1.50 MB` commands (`for-each-ref --sort=-committerdate refs/tags` on repos with 0 tags) where static binary mapping dominates.

### Chromium (`1,904,542` commits, `526,711` files, 75 MB index, 55 packs) Highlights

| Command | `ugit` Wall | `git` Wall | Speed vs `git` | `ugit` Peak RSS | `git` Peak RSS | RSS vs `git` |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `status --porcelain -b` *(526K index, no-checkout)* | **131.79 ms** | 3,502.02 ms | **26.57×** | **114.84 MB** | 453.85 MB | **-74.7%** |
| `status --porcelain=v2 -b` *(526K index, no-checkout)* | **150.33 ms** | 3,658.60 ms | **24.34×** | **114.97 MB** | 454.30 MB | **-74.7%** |
| `rev-list --max-count=500 --parents HEAD` | **1.21 ms** | 9.35 ms | **7.74×** | **1.36 MB** | 54.61 MB | **-97.5%** |
| `ls-files` (526,711 files) | **64.57 ms** | 221.92 ms | **3.44×** | **1.61 MB** | 182.07 MB | **-99.1%** |
| `rev-list --left-right --count HEAD~500...HEAD~1000` | **4.05 ms** | 13.13 ms | **3.24×** | **1.49 MB** | 86.88 MB | **-98.3%** |
| `log --oneline -n 50` | **4.00 ms** | 12.85 ms | **3.21×** | **6.40 MB** | 64.44 MB | **-90.1%** |
| `log --oneline -n 500` | **15.73 ms** | 36.66 ms | **2.33×** | **28.44 MB** | 133.66 MB | **-78.7%** |
| `diff --name-only HEAD~1..HEAD` | **3.82 ms** | 7.55 ms | **1.98×** | **8.29 MB** | 14.99 MB | **-44.7%** |
| `ls-tree -r --name-only HEAD` (526,711 files) | **223.81 ms** | 379.58 ms | **1.70×** | **48.65 MB** | 66.72 MB | **-27.1%** |
| `show HEAD` | **6.34 ms** | 10.63 ms | **1.68×** | **12.32 MB** | 27.91 MB | **-55.8%** |

---

## 2. Full-History Linux Kernel (`torvalds/linux.git`) — v0.6.0 (`25/25` Wall Wins)

![Full-History Linux Kernel ugit vs git Wall Speedup and Peak RSS Reduction](assets/linux_kernel_vs_git.svg)

Repository scale: **1,510,518 commits**, **97,402 tracked files**, **957 tags**, **2.39 GB** of packs (including a **1.8 GB** `.pack` with a **236 MB** `.idx`).

| Command | `ugit` Wall | `git` Wall | Speed vs `git` | `ugit` Peak RSS | `git` Peak RSS | RSS vs `git` |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `show --stat --patch --no-color HEAD` | **12.10 ms** | 868.20 ms | **71.75×** | **4.01 MB** | 294.02 MB | **-98.6%** |
| `for-each-ref --sort=-committerdate refs/tags` | **3.36 ms** | 27.74 ms | **8.25×** | **1.99 MB** | 136.82 MB | **-98.5%** |
| `rev-list --max-count=500 --parents HEAD` | **1.17 ms** | 9.46 ms | **8.09×** | **1.36 MB** | 56.03 MB | **-97.6%** |
| `show-ref --tags` | **2.51 ms** | 16.83 ms | **6.70×** | **1.74 MB** | 135.97 MB | **-98.7%** |
| `merge-base HEAD~10 HEAD~50` | **2.00 ms** | 10.03 ms | **5.03×** | **1.36 MB** | 42.15 MB | **-96.8%** |
| `merge-base --is-ancestor HEAD~50 HEAD` | **1.41 ms** | 5.78 ms | **4.11×** | **1.36 MB** | 14.45 MB | **-90.6%** |
| `ls-files` (97,402 files) | **10.49 ms** | 37.29 ms | **3.56×** | **1.61 MB** | 27.32 MB | **-94.1%** |
| `cat-file -t HEAD` | **1.04 ms** | 3.67 ms | **3.54×** | **1.36 MB** | 2.38 MB | **-42.8%** |
| `symbolic-ref HEAD` | **0.99 ms** | 3.29 ms | **3.31×** | **1.36 MB** | 1.38 MB | **-0.8%** |
| `rev-parse HEAD` | **1.17 ms** | 3.32 ms | **2.84×** | **1.36 MB** | 1.66 MB | **-17.7%** |
| `diff --name-only HEAD~1..HEAD` | **1.89 ms** | 5.34 ms | **2.82×** | **1.99 MB** | 6.15 MB | **-67.7%** |
| `diff --raw --no-abbrev -z HEAD~1..HEAD` | **1.86 ms** | 5.21 ms | **2.80×** | **1.99 MB** | 6.27 MB | **-68.3%** |
| `for-each-ref porcelain refs/heads refs/remotes` | **1.38 ms** | 3.48 ms | **2.52×** | **1.74 MB** | 1.80 MB | **-3.7%** |
| `log --oneline -n 50` | **4.02 ms** | 10.09 ms | **2.51×** | **2.24 MB** | 33.52 MB | **-93.3%** |
| `rev-list --left-right --count HEAD~500...HEAD~1000` | **27.34 ms** | 63.55 ms | **2.33×** | **55.82 MB** | 98.55 MB | **-43.4%** |
| `status --porcelain=v2 -b` (97,402 files) | **182.04 ms** | 377.71 ms | **2.08×** | **19.39 MB** | 27.53 MB | **-29.6%** |
| `tag` (list all 957 kernel tags) | **2.09 ms** | 4.29 ms | **2.05×** | **1.86 MB** | 1.75 MB | +6.5% |
| `diff HEAD~1..HEAD` | **12.03 ms** | 23.65 ms | **1.97×** | **3.81 MB** | 11.90 MB | **-68.0%** |
| `status --porcelain -b` (97,402 files) | **191.30 ms** | 365.21 ms | **1.91×** | **19.27 MB** | 27.53 MB | **-30.0%** |
| `diff --numstat -z HEAD~1..HEAD` | **11.66 ms** | 21.63 ms | **1.85×** | **3.80 MB** | 9.97 MB | **-61.9%** |
| `diff --shortstat HEAD~1..HEAD` | **12.49 ms** | 21.64 ms | **1.73×** | **3.80 MB** | 9.89 MB | **-61.5%** |
| `log --oneline -n 500` | **19.10 ms** | 33.02 ms | **1.73×** | **3.99 MB** | 150.65 MB | **-97.3%** |
| `ls-tree -r --name-only HEAD` (97,402 files) | **59.41 ms** | 96.00 ms | **1.62×** | **13.99 MB** | 215.68 MB | **-93.5%** |
| `log -n 50 --raw -z (paseo)` | **25.43 ms** | 39.89 ms | **1.57×** | **6.99 MB** | 158.26 MB | **-95.6%** |
| `ls-tree -r -z --name-only HEAD` (97,402 files) | **59.24 ms** | 89.12 ms | **1.50×** | **14.11 MB** | 215.30 MB | **-93.4%** |

### Key Optimization Rounds (Rounds 20–30)
- **Round 30 (`d3d6472`, `f050930`, `worktree.zig`, `commands.zig`, `graph.zig`)**: Direct `ArrayList` `LsTreeSink` + `FastOut` batching (eliminating `285.6M Ir` of `compiler_rt.memcpySmall` in `ls-tree`), inline `readIntFast` `parseOctalMode`, 16-byte SIMD `eqlFast` + basename-only status comparisons (`linux status`: `225.6 → 179.1 ms`, **-20.6%**; `chromium ls-tree`: `237.0 → 216.4 ms`), and committer-timestamp ordering in `aheadBehindFast` to avoid vendor-branch generation walks (`freebsd rev-list --left-right --count`: `89.98 → 5.60 ms`). *(Reverted 3 further `pack.zig` window/mmap experiments — 512 MiB lazy `.idx` mmap, 8 KiB × 256 `.idx` cache, and 64 KiB clustered window — confirming the speed/RSS Pareto floor.)*
- **Round 29 (`1edae9d`, `f317edd`, `d0988e3`, `40d5877`)**:
  - `@Vector(@sizeOf(T), u8)` `@bitCast` `readIntFast` across `zlib.zig`, `worktree.zig`, `commit_graph.zig`, `pack.zig`, `sha1.zig` (fixing Zig 0.17 `-Osmall`'s 43-instruction un-unrolled `std.mem.readInt` byte loop).
  - `zlib.zig`: `noinline` hoisted `decodeHuffmanBlock` with 2-literal unroll and `u16`-lane SIMD `adler32Update` (`llvm log --raw -z` Callgrind `Ir`: `203.5M → 132.2M`, **-35.0%**).
  - `worktree.zig` / `commands.zig`: 128 KiB streaming `IndexStream` `ls-files` (`chromium ls-files`: `253.6 ms / 77.3 MB → 64.6 ms / 1.61 MB`, **-99.1% RSS** vs `git`), `MADV_SEQUENTIAL` index `mmap`, and direct `FastOut` + SIMD hex/mode formatting for `status v1/v2` (**3.6×–4.6× faster** than `v0.5.0`).
  - `commit_graph.zig` / `graph.zig` / `display.zig`: lazy commit-graph `mmap`, open-addressed `FastU32Map` (`-78%` mmaps), 4-ary key-inline heaps, and zero-copy log formatting (`linux log -n 500`: `49.0 MB → 3.99 MB`, **-97.3% RSS** vs `git`).
  - `pack.zig` / `sha1.zig`: `orderOid` + interpolation probe on mmapped `.idx`, 16-slot LRU adaptive pack window cache (`chromium ls-tree` `preadv`: `22,408 → 1,864`, **-91.7%**).
- **Round 28 (`3c0156b`, `objects.zig`, `pack.zig`, `zlib.zig`)**: Portable 16-byte `@Vector(16, u8)` `copyBytes` / `dupeBytes` (SSE2 / NEON) bypassing `-Osmall`'s byte-at-a-time `compiler_rt.memcpy` (`llvm log --raw -z`: `261.36M → 203.53M Ir`, **-22.1%**). *(Reverted 4-way CLOCK + secant `.idx` probe + 4 KB `CommitIndexMap` pages after trace analysis showed `1,688/1,792` `.idx` reads were compulsory misses.)*
- **Round 27 (`e216bbd`, `pack.zig`)**: Lazy `.pack` file opening (`ensurePackOpen`) with `preadv(1032)` `.idx` header validation ahead of `mmap` to avoid Linux 64 KB `fault_around_bytes` RSS inflation on unused packs.
- **Round 26 (`7f6e3ce`, `pack.zig`, `worktree.zig`)**: 64-bit lazy `MADV_RANDOM` `.idx` `mmap` capped at `64 MB` and 2-level subtree expansion in `streamLsTree` for skewed monorepos.
- **Rounds 20–25 (`78af78e`..`e7aa4dd`)**: Prefix-filtered `refsWithPrefix`, bounded inline `.idx` budget + MRU `last_hit_pack` + `2M`-entry/`256 MB` index caps, 64-bit branchless `BitReader.refill` + 9-bit `DynLitTable`, commit-graph `u32` `logFast` + 4 MB `TreeByteCache`, parallel `ls-tree -z`, peeled `packed-refs` `^<oid>`, SIMD tree-diff prefix skip, and zero-inflate `cat-file`.

---

## 3. Packed Repository (`fixture_repo`: 200 commits, 150 files, 39 tags)

![30 Rounds of Optimization: Callgrind Ir Reduction and Mega-Repo Latency Breakthroughs](assets/optimization_trajectory.svg)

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

- **`x86_64-linux-musl` (`ReleaseSmall`)**: **1,638,424 bytes** (static pure-Zig binary, zero libc, zero shared libraries).
- **`arm-linux-musleabihf` (`-Dcpu=cortex_a7 -Doptimize=ReleaseSmall`)**: static hard-float EABI ARMv7 binary, validated with `scripts/release.py:validate_elf(..., 'armv7')` (cross-compiled and ELF-validated on x86-64 host, not executed on physical printer board).
- **Profiling tooling**: Native wall/CPU/RSS via C `wait4` harness, instruction counts & SVG flamegraphs via `valgrind --tool=callgrind` (simulated `Ir`), syscall profiles via `strace -f -c`, and `-Osmall` disassembly via `objdump -d`. Hardware PMU (`perf`) and eBPF (`bpftrace`/`BCC`) are not installed in this container VM.
- **Verification gates**: `zig fmt --check`, `zig test` (`-Odebug` & `-Osafe`, **67/67** tests with `std.testing.allocator` leak checking), `misra_lint` (**0** findings), `tests/conformance.py` (**271/271** byte-for-byte Git checks).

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
  --out .scratch/bench/vs_git/megarepos_top10_v060.json
```
