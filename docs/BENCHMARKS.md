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
| `show --stat --patch --no-color HEAD` | **32.72 ms** | 891.48 ms | **27.24×** | **2.91 MB** | 294.78 MB | **-99.0%** |
| `show-ref --tags` | **2.61 ms** | 21.36 ms | **8.20×** | **1.58 MB** | 136.50 MB | **-98.8%** |
| `merge-base --is-ancestor HEAD~100 HEAD` | **2.02 ms** | 8.10 ms | **4.01×** | **1.58 MB** | 23.57 MB | **-93.3%** |
| `merge-base HEAD~10 HEAD~50` | **2.51 ms** | 8.77 ms | **3.50×** | **1.70 MB** | 42.00 MB | **-95.9%** |
| `symbolic-ref --quiet HEAD` | **1.15 ms** | 3.87 ms | **3.36×** | **1.21 MB** | 1.38 MB | **-12.2%** |
| `rev-parse HEAD` | **1.17 ms** | 3.86 ms | **3.29×** | **1.21 MB** | 1.66 MB | **-27.1%** |
| `cat-file -t HEAD` | **1.50 ms** | 4.56 ms | **3.04×** | **1.33 MB** | 2.43 MB | **-45.2%** |
| `diff --name-only HEAD~1..HEAD` | **2.83 ms** | 6.39 ms | **2.26×** | **1.83 MB** | 6.14 MB | **-70.2%** |
| `tag` (list all kernel tags) | **2.46 ms** | 4.89 ms | **1.99×** | **1.46 MB** | 1.75 MB | **-16.9%** |
| `log --oneline -n 50` | **5.56 ms** | 10.88 ms | **1.96×** | **2.33 MB** | 33.33 MB | **-93.0%** |
| `diff HEAD~1..HEAD` | **17.39 ms** | 25.09 ms | **1.44×** | **2.83 MB** | 11.69 MB | **-75.8%** |
| `log --oneline -n 500` | **26.75 ms** | 37.70 ms | **1.41×** | **2.70 MB** | 150.71 MB | **-98.2%** |
| `diff --shortstat HEAD~1..HEAD` | **16.93 ms** | 23.32 ms | **1.38×** | **2.83 MB** | 9.97 MB | **-71.6%** |
| `ls-files` (97,402 files) | **30.34 ms** | 41.46 ms | **1.37×** | **11.33 MB** | 27.32 MB | **-58.5%** |
| `ls-tree -r --name-only HEAD` (97,402 files) | 135.94 ms | 107.90 ms | 0.79× | **3.83 MB** | 215.98 MB | **-98.2%** |
| `rev-list --left-right --count HEAD~100...HEAD` | 27.59 ms | 21.66 ms | 0.78× | **2.20 MB** | 90.98 MB | **-97.6%** |
| `status --porcelain -b` (97,402 files) | 588.95 ms | 390.43 ms | 0.66× | **19.08 MB** | 27.54 MB | **-30.7%** |

### Key Takeaways on the Linux Kernel
- **17/17 Linux kernel commands use less peak RSS than system `git`** (**-12.2% to -99.0% less RAM**) and **14/17 are faster in wall time than `git`** (up to **27.24× faster**).
- **Byte-level common prefix/suffix trimming before `splitLines` (`trimCommonBytes` + `findHunkContextInPrefix`)** (`src/diff.zig`) + chunked overlapping LZ77 copy (`src/zlib.zig`) flipped both `diff HEAD~1..HEAD` (**17.39 ms**, **1.44× faster than `git`**, `-75.8%` RAM) and `diff --shortstat` (**16.93 ms**, **1.38× faster than `git`**, `-71.6%` RAM) past `git`, and drove `show --stat --patch HEAD` to **32.72 ms** (**27.24× faster than `git`**, `-99.0%` RAM).
- **Upstream-Git-parity pack reads (`Repo.object` vs `Repo.objectVerified` in `fsck`) + delta-base-only `obj_cache` + 8-bit `DynLitTable`** (`src/Repo.zig`, `src/pack.zig`, `src/zlib.zig`) flipped `log --oneline -n 500` past `git` at **26.75 ms** (**1.41× faster than `git`**, `-98.2%` RAM) and cut `ls-tree -r` to **135.94 ms** (`0.79×` vs `git`, `-98.2%` RAM).
- **Uniform SHA-1 interpolation search + zero-syscall same-page bracketing + largest-pack-first ordering** (`src/pack.zig`, `src/commit_graph.zig`) cut `ls-tree -r` `preadv` syscalls by >2× and accelerated `diff --name-only` to **2.83 ms** (**2.26× faster than `git`**).
- **Direct `u32` commit-graph index walks + generation-ordered `merge-base` + 512 KiB `CDAT`/`OIDL` page cache** deliver **2.02 ms** `merge-base --is-ancestor` (**4.01× faster than `git`**) and **2.51 ms** `merge-base` (**3.50× faster than `git`**).

---

## 3. Cumulative Optimization Gains (Baseline → Round 4, `fixture_repo`)

| Command (`ReleaseSafe`) | Baseline `Ir` | Round 4 `Ir` | `Ir` Reduction | `Ir` Speedup |
| --- | ---: | ---: | ---: | ---: |
| `describe` | 59,030,987,337 | **11,848,655** | **-99.98%** | **4,982×** |
| `for-each-ref` | 24,232,133,766 | **9,667,089** | **-99.96%** | **2,507×** |
| `fsck --full` | 19,082,664,745 | **36,563,988** | **-99.81%** | **522×** |
| `log` | 745,060,370 | **2,742,859** | **-99.63%** | **272×** |
| `status --porcelain -b` | 73,776,265 | **2,706,867** | **-96.33%** | **27.3×** |
