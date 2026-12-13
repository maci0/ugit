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
| `show --stat --patch ... HEAD` | **93.99 ms** | 921.58 ms | **9.81×** | **4.02 MB** | 298.65 MB | **-98.7%** |
| `show-ref --tags` | **2.84 ms** | 16.67 ms | **5.86×** | **1.46 MB** | 163.02 MB | **-99.1%** |
| `rev-parse HEAD` | **1.21 ms** | 3.80 ms | **3.15×** | **1.09 MB** | 1.66 MB | **-34.4%** |
| `symbolic-ref --quiet HEAD` | **1.38 ms** | 4.06 ms | **2.93×** | **1.09 MB** | 1.38 MB | **-21.0%** |
| `cat-file -t HEAD` | **2.01 ms** | 4.82 ms | **2.40×** | **1.21 MB** | 2.78 MB | **-56.5%** |
| `diff --name-only HEAD~1..HEAD` | **2.85 ms** | 5.75 ms | **2.01×** | **1.71 MB** | 8.39 MB | **-79.6%** |
| `tag` (list all kernel tags) | **2.45 ms** | 4.61 ms | **1.88×** | **1.34 MB** | 1.75 MB | **-23.8%** |
| `merge-base --is-ancestor HEAD~100 HEAD` | **5.06 ms** | 6.49 ms | **1.28×** | **1.09 MB** | 44.02 MB | **-97.5%** |
| `log --oneline -n 50` | **8.61 ms** | 9.62 ms | **1.12×** | **1.84 MB** | 55.19 MB | **-96.7%** |
| `ls-files` (97,402 files) | **35.43 ms** | 37.46 ms | **1.06×** | **11.21 MB** | 27.31 MB | **-58.9%** |
| `merge-base HEAD~10 HEAD~50` | 7.31 ms | 7.11 ms | 0.97× | **1.21 MB** | 64.69 MB | **-98.1%** |
| `log --oneline -n 500` | 41.48 ms | 29.50 ms | 0.71× | **2.96 MB** | 195.92 MB | **-98.5%** |
| `diff --shortstat HEAD~1..HEAD` | 56.10 ms | 35.77 ms | 0.64× | **3.55 MB** | 13.16 MB | **-73.0%** |
| `diff HEAD~1..HEAD` | 58.64 ms | 27.13 ms | 0.46× | **3.55 MB** | 15.93 MB | **-77.7%** |
| `status --porcelain -b` (97,402 files) | 1,086.59 ms | 409.97 ms | 0.38× | **21.09 MB** | 27.57 MB | **-23.5%** |
| `ls-tree -r --name-only HEAD` (97,402 files) | 302.80 ms | 96.77 ms | 0.32× | **3.59 MB** | 217.57 MB | **-98.4%** |
| `rev-list --left-right --count HEAD~100...HEAD` | 119.86 ms | 15.04 ms | 0.13× | **2.09 MB** | 91.43 MB | **-97.7%** |

### Key Takeaways on the Linux Kernel
- **17/17 Linux kernel commands use less peak RSS than system `git`** (**-21.0% to -99.1% less RAM**) and **10/17 are faster in wall time than `git`** (plus `merge-base HEAD~10 HEAD~50` essentially tied at `7.31 ms` vs `7.11 ms` at `-98.1%` RAM).
- **Seeked `commit-graph` v1 / `commit-graph-chain` reader** (`src/commit_graph.zig`) with generation-number pruning cut `merge-base --is-ancestor` to **5.06 ms** (`1.28×` faster than `git`, `-97.5%` RAM), `merge-base HEAD~10 HEAD~50` to **7.31 ms** (**68.8× faster** than pre-R5, `-98.1%` RAM), and `rev-list --left-right --count` by **4.4×** (`527.6 ms → 119.9 ms`, `-97.7%` RAM).
- **Zero-alloc `streamLsFiles`** + single-pass `validPath` cut `ls-files` (97,402 files) from `120.7 ms / 23.6 MB` to **35.43 ms / 11.21 MB** (**1.06× faster than `git`**, **-58.9% RAM**).
- **Lockstep subtree-OID pruning** in `src/diff.zig` delivers **2.01× faster** `diff --name-only` (`2.85 ms`) and **9.81× faster** `show HEAD` (`93.99 ms`, `-98.7%` RAM) than `git`.

---

## 3. Cumulative Optimization Gains (Baseline → Round 4, `fixture_repo`)

| Command (`ReleaseSafe`) | Baseline `Ir` | Round 4 `Ir` | `Ir` Reduction | `Ir` Speedup |
| --- | ---: | ---: | ---: | ---: |
| `describe` | 59,030,987,337 | **11,848,655** | **-99.98%** | **4,982×** |
| `for-each-ref` | 24,232,133,766 | **9,667,089** | **-99.96%** | **2,507×** |
| `fsck --full` | 19,082,664,745 | **36,563,988** | **-99.81%** | **522×** |
| `log` | 745,060,370 | **2,742,859** | **-99.63%** | **272×** |
| `status --porcelain -b` | 73,776,265 | **2,706,867** | **-96.33%** | **27.3×** |
