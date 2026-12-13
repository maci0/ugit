# ugit Benchmarks (Side-by-Side vs System Git)

All measurements compare static pure-Zig `ugit` (`ReleaseSmall`, zero libc, Zig 0.17.1, Linux x86-64) against system `git` on the same repository and warm page cache. Wall time, CPU time, and true child peak resident memory (`ru_maxrss`) are measured with a standalone C `wait4` harness (no parent-runtime RSS floor).

---

## 1. Packed Repository (`fixture_repo`: 200 commits, 150 files, 39 tags)

| Command | `ugit` Wall | `git` Wall | Speed vs `git` | `ugit` Peak RSS | `git` Peak RSS | RSS vs `git` | `ugit` Callgrind `Ir` (`ReleaseSafe`) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `diff --no-color HEAD~1..HEAD` | **2.32 ms** | 5.58 ms | **2.40×** | **1,232 KB** | 2,884 KB | **-57.3%** | 1,863,757 |
| `show --stat --patch ... HEAD` | **2.22 ms** | 5.02 ms | **2.26×** | **1,232 KB** | 3,072 KB | **-59.9%** | 1,876,753 |
| `log HEAD~50..HEAD ...` | **2.53 ms** | 5.54 ms | **2.19×** | **1,296 KB** | 2,728 KB | **-52.5%** | 2,742,859 |
| `status --porcelain -b` | **3.34 ms** | 6.83 ms | **2.05×** | **1,360 KB** | 2,956 KB | **-54.0%** | 2,706,867 |
| `fsck --full` | **15.91 ms** | 31.80 ms | **2.00×** | **1,680 KB** | 3,224 KB | **-47.9%** | 36,563,988 |
| `rev-list HEAD --count` | **3.87 ms** | 6.37 ms | **1.65×** | **1,232 KB** | 2,432 KB | **-49.3%** | — |
| `for-each-ref ... refs/tags` | **4.81 ms** | 6.62 ms | **1.38×** | **1,232 KB** | 2,720 KB | **-54.7%** | 9,667,089 |
| `merge-base --is-ancestor` | **3.42 ms** | 4.49 ms | **1.31×** | **1,232 KB** | 2,468 KB | **-50.1%** | — |
| `blame -L 1,20 HEAD -- <file>` | **6.25 ms** | 6.58 ms | **1.05×** | **1,232 KB** | 2,964 KB | **-58.4%** | 4,372,918 |
| `describe --always --tags --long --dirty` | **5.79 ms** | 5.87 ms | **1.01×** | **1,424 KB** | 2,944 KB | **-51.6%** | 11,848,655 |

**10/10 commands are faster than system `git` (1.01×–2.40×) while using 47.9%–59.9% less peak RSS.**

---

## 2. Full-History Linux Kernel (`torvalds/linux.git`)

Repository scale: **1,510,518 commits**, **97,402 tracked files**, **2.4 GB** of packs (including a **1.8 GB** `.pack` with a **236 MB** `.idx`, cloned via `git clone --filter=blob:none` with full 20-year commit/tree history and all 97,402 HEAD files checked out).

| Command | `ugit` Wall | `git` Wall | Speed vs `git` | `ugit` Peak RSS | `git` Peak RSS | RSS vs `git` |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `show --stat --patch --no-color HEAD` | **31.81 ms** | 951.57 ms | **29.92×** | **2.93 MB** | 294.49 MB | **-99.0%** |
| `show-ref --tags` | **2.83 ms** | 23.55 ms | **8.31×** | **1.58 MB** | 136.33 MB | **-98.8%** |
| `rev-parse HEAD` | **1.26 ms** | 4.63 ms | **3.69×** | **1.21 MB** | 1.66 MB | **-27.1%** |
| `merge-base --is-ancestor HEAD~100 HEAD` | **2.70 ms** | 8.82 ms | **3.27×** | **12.96 MB** | 23.56 MB | **-45.0%** |
| `symbolic-ref --quiet HEAD` | **1.34 ms** | 4.21 ms | **3.15×** | **1.21 MB** | 1.38 MB | **-12.2%** |
| `merge-base HEAD~10 HEAD~50` | **3.12 ms** | 9.77 ms | **3.13×** | **15.46 MB** | 42.05 MB | **-63.2%** |
| `cat-file -t HEAD` | **1.59 ms** | 4.62 ms | **2.91×** | **1.33 MB** | 2.43 MB | **-45.2%** |
| `diff --name-only HEAD~1..HEAD` | **2.77 ms** | 6.83 ms | **2.46×** | **1.83 MB** | 6.28 MB | **-70.8%** |
| `tag` (list all kernel tags) | **2.50 ms** | 4.97 ms | **1.99×** | **1.46 MB** | 1.75 MB | **-16.9%** |
| `log --oneline -n 50` | **6.28 ms** | 11.81 ms | **1.88×** | **14.33 MB** | 33.33 MB | **-57.0%** |
| `rev-list --left-right --count HEAD~100...HEAD` | **13.53 ms** | 23.64 ms | **1.75×** | **53.89 MB** | 91.01 MB | **-40.8%** |
| `diff HEAD~1..HEAD` | **17.89 ms** | 25.72 ms | **1.44×** | **2.79 MB** | 11.70 MB | **-76.1%** |
| `diff --shortstat HEAD~1..HEAD` | **18.83 ms** | 26.00 ms | **1.38×** | **2.79 MB** | 9.96 MB | **-72.0%** |
| `log --oneline -n 500` | **31.47 ms** | 40.01 ms | **1.27×** | **50.63 MB** | 150.77 MB | **-66.4%** |
| `ls-files` (97,402 files) | **35.99 ms** | 40.90 ms | **1.14×** | **11.33 MB** | 27.32 MB | **-58.5%** |
| `ls-tree -r --name-only HEAD` (97,402 files) | 135.29 ms | 111.70 ms | 0.83× | **3.83 MB** | 215.83 MB | **-98.2%** |
| `status --porcelain -b` (97,402 files) | 599.92 ms | 433.29 ms | 0.72× | **19.21 MB** | 27.58 MB | **-30.4%** |

### Key Takeaways on the Linux Kernel
- **17/17 Linux kernel commands use less peak RSS than system `git`** (**-12.2% to -99.0% less RAM**) and **15/17 are faster in wall time than `git`** (up to **29.92× faster**).
- **LUT-based path quoting + per-directory `prefix_needs_quote` caching + fast `parseOctalMode`** (`src/worktree.zig`) + wrapping SIMD `adler32` (`src/zlib.zig`) eliminated ~70M instructions from `ls-tree -r` (`0.83×` vs `git` at **-98.2% RAM**) and drove `show --stat --patch HEAD` to **31.81 ms** (**29.92× faster than `git`**, `-99.0%` RAM).
- **Bounded read-only `std.Io.File.MemoryMap` (`populate = false`, `MADV.RANDOM`, 32 MiB cap on 32-bit ARMv7 with page-cache fallback)** (`src/commit_graph.zig`) flipped `rev-list --left-right --count HEAD~100...HEAD` past `git` at **13.53 ms** (**1.75× faster than `git`**, `-40.8%` RAM).
- **Byte-level common prefix/suffix trimming before `splitLines` (`trimCommonBytes` + `findHunkContextInPrefix`)** (`src/diff.zig`) + chunked overlapping LZ77 copy (`src/zlib.zig`) flipped both `diff HEAD~1..HEAD` (**17.89 ms**, **1.44× faster than `git`**, `-76.1%` RAM) and `diff --shortstat` (**18.83 ms**, **1.38× faster than `git`**, `-72.0%` RAM) past `git`.
- **Upstream-Git-parity pack reads (`Repo.object` vs `Repo.objectVerified` in `fsck`) + delta-base-only `obj_cache` + 8-bit `DynLitTable` + uniform SHA-1 interpolation search** (`src/Repo.zig`, `src/pack.zig`, `src/zlib.zig`) flipped `log --oneline -n 500` past `git` (**1.27×**, `-66.4%` RAM) and cut `ls-tree -r` from `308 ms` → `135 ms`.

---

## 3. Cumulative Optimization Gains (Baseline → Round 4, `fixture_repo`)

| Command (`ReleaseSafe`) | Baseline `Ir` | Round 4 `Ir` | `Ir` Reduction | `Ir` Speedup |
| --- | ---: | ---: | ---: | ---: |
| `describe` | 59,030,987,337 | **11,848,655** | **-99.98%** | **4,982×** |
| `for-each-ref` | 24,232,133,766 | **9,667,089** | **-99.96%** | **2,507×** |
| `fsck --full` | 19,082,664,745 | **36,563,988** | **-99.81%** | **522×** |
| `log` | 745,060,370 | **2,742,859** | **-99.63%** | **272×** |
| `status --porcelain -b` | 73,776,265 | **2,706,867** | **-96.33%** | **27.3×** |
