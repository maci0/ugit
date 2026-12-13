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
| `show --stat --patch ... HEAD` | **95.39 ms** | 896.50 ms | **9.40×** | **4.17 MB** | 293.90 MB | **-98.6%** |
| `show-ref --tags` | **3.15 ms** | 24.26 ms | **7.71×** | **1.49 MB** | 136.33 MB | **-98.9%** |
| `merge-base HEAD~10 HEAD~50` | **2.82 ms** | 10.18 ms | **3.62×** | **1.24 MB** | 41.75 MB | **-97.0%** |
| `merge-base --is-ancestor HEAD~100 HEAD` | **2.40 ms** | 8.19 ms | **3.42×** | **1.24 MB** | 23.41 MB | **-94.7%** |
| `symbolic-ref --quiet HEAD` | **1.29 ms** | 4.13 ms | **3.19×** | **0.99 MB** | 1.38 MB | **-28.1%** |
| `rev-parse HEAD` | **1.25 ms** | 3.95 ms | **3.16×** | **0.99 MB** | 1.66 MB | **-40.3%** |
| `cat-file -t HEAD` | **1.74 ms** | 4.60 ms | **2.65×** | **1.24 MB** | 2.43 MB | **-49.0%** |
| `tag` (list all kernel tags) | **2.74 ms** | 5.31 ms | **1.94×** | **1.24 MB** | 1.75 MB | **-29.2%** |
| `diff --name-only HEAD~1..HEAD` | **3.65 ms** | 6.41 ms | **1.76×** | **1.68 MB** | 6.25 MB | **-73.2%** |
| `ls-files` (97,402 files) | **28.48 ms** | 41.94 ms | **1.47×** | **11.18 MB** | 27.21 MB | **-58.9%** |
| `log --oneline -n 50` | **8.87 ms** | 11.82 ms | **1.33×** | **2.05 MB** | 33.30 MB | **-93.8%** |
| `log --oneline -n 500` | 47.11 ms | 40.40 ms | 0.86× | **3.18 MB** | 150.70 MB | **-97.9%** |
| `rev-list --left-right --count HEAD~100...HEAD` | 30.92 ms | 22.99 ms | 0.74× | **1.74 MB** | 90.96 MB | **-98.1%** |
| `diff --shortstat HEAD~1..HEAD` | 55.35 ms | 30.41 ms | 0.55× | **3.73 MB** | 10.13 MB | **-63.2%** |
| `status --porcelain -b` (97,402 files) | 738.66 ms | 405.39 ms | 0.55× | **19.11 MB** | 27.59 MB | **-30.7%** |
| `diff HEAD~1..HEAD` | 57.55 ms | 25.44 ms | 0.44× | **3.73 MB** | 11.75 MB | **-68.3%** |
| `ls-tree -r --name-only HEAD` (97,402 files) | 308.37 ms | 118.31 ms | 0.38× | **3.74 MB** | 215.71 MB | **-98.3%** |

### Key Takeaways on the Linux Kernel
- **17/17 Linux kernel commands use less peak RSS than system `git`** (**-28.1% to -98.9% less RAM**) and **11/17 are faster in wall time than `git`** (up to **9.40× faster**).
- **Direct `u32` commit-graph index walks + 256 KiB `CDAT`/`OIDL` page cache** (`src/commit_graph.zig`, `src/graph.zig`) cut `merge-base HEAD~10 HEAD~50` to **2.82 ms** (**3.62× faster than `git`**, **178× faster** than pre-R5, `-97.0%` RAM), `merge-base --is-ancestor` to **2.40 ms** (**3.42× faster than `git`**, `-94.7%` RAM), and `rev-list --left-right --count` to **30.92 ms** (**17.1× faster** than R5, `-98.1%` RAM).
- **`.git/index` `TREE` cache-tree root OID fast path + per-directory tracked slice caching** cut `status --porcelain -b` (97,402 files) by **348 ms** (`1,086.6 ms → 738.66 ms`, `-30.7%` RAM vs `git`).
- **Zero-alloc `streamLsFiles`** + single-pass `validPath` delivers **28.48 ms** `ls-files` (**1.47× faster than `git`**, `-58.9%` RAM).

---

## 3. Cumulative Optimization Gains (Baseline → Round 4, `fixture_repo`)

| Command (`ReleaseSafe`) | Baseline `Ir` | Round 4 `Ir` | `Ir` Reduction | `Ir` Speedup |
| --- | ---: | ---: | ---: | ---: |
| `describe` | 59,030,987,337 | **11,848,655** | **-99.98%** | **4,982×** |
| `for-each-ref` | 24,232,133,766 | **9,667,089** | **-99.96%** | **2,507×** |
| `fsck --full` | 19,082,664,745 | **36,563,988** | **-99.81%** | **522×** |
| `log` | 745,060,370 | **2,742,859** | **-99.63%** | **272×** |
| `status --porcelain -b` | 73,776,265 | **2,706,867** | **-96.33%** | **27.3×** |
