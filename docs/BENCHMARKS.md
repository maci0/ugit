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
| `show --stat --patch ... HEAD` | **90.99 ms** | 901.15 ms | **9.90×** | **3.80 MB** | 296.64 MB | **-98.7%** |
| `show-ref --tags` | **2.85 ms** | 14.67 ms | **5.15×** | **1.59 MB** | 163.60 MB | **-99.0%** |
| `rev-parse HEAD` | **1.21 ms** | 3.87 ms | **3.20×** | **1.21 MB** | 1.66 MB | **-26.9%** |
| `symbolic-ref --quiet HEAD` | **1.39 ms** | 4.10 ms | **2.96×** | **1.21 MB** | 1.38 MB | **-11.9%** |
| `cat-file -t HEAD` | **1.62 ms** | 4.65 ms | **2.87×** | **1.21 MB** | 2.76 MB | **-56.2%** |
| `diff --name-only HEAD~1..HEAD` | **3.15 ms** | 7.07 ms | **2.24×** | **1.59 MB** | 8.33 MB | **-81.0%** |
| `tag` (list all kernel tags) | **2.59 ms** | 4.64 ms | **1.79×** | **1.46 MB** | 1.75 MB | **-16.5%** |
| `log --oneline -n 50` | **8.51 ms** | 10.39 ms | **1.22×** | **1.71 MB** | 55.50 MB | **-96.9%** |
| `log --oneline -n 500` | 48.20 ms | 31.75 ms | 0.66× | **2.84 MB** | 196.08 MB | **-98.6%** |
| `diff HEAD~1..HEAD` | 57.52 ms | 25.01 ms | 0.43× | **3.35 MB** | 16.18 MB | **-79.3%** |
| `diff --shortstat HEAD~1..HEAD` | 58.36 ms | 24.00 ms | 0.41× | **3.34 MB** | 13.22 MB | **-74.7%** |
| `ls-tree -r --name-only HEAD` (97,402 files) | 274.67 ms | 95.23 ms | 0.35× | **3.34 MB** | 218.00 MB | **-98.5%** |
| `ls-files` (97,402 files) | 110.75 ms | 38.20 ms | 0.34× | **18.71 MB** | 27.31 MB | **-31.5%** |
| `status --porcelain -b` (97,402 files) | 1,194.24 ms | 404.64 ms | 0.34× | **21.09 MB** | 27.59 MB | **-23.6%** |
| `merge-base --is-ancestor HEAD~100 HEAD` | 25.98 ms | 7.27 ms | 0.28× | **2.09 MB** | 43.62 MB | **-95.2%** |
| `merge-base HEAD~10 HEAD~50` | 25.15 ms | 6.87 ms | 0.27× | **2.21 MB** | 65.39 MB | **-96.6%** |
| `rev-list --left-right --count HEAD~100...HEAD` | 527.62 ms | 15.57 ms | 0.03× | **5.42 MB** | 91.50 MB | **-94.1%** |

### Key Takeaways on the Linux Kernel
- **17/17 Linux kernel commands use less peak RSS than system `git`** (**-11.9% to -99.0% less RAM**): seeked `.idx` fanout lookup + adaptive 8 KiB pack read window + zero-copy `indexBorrowed` + streaming `TreeIter`/`streamLsTree` keep peak RSS at **1.21–3.80 MB** on pack/graph/diff commands (vs `git`'s **43–297 MB**) and **18.7–21.1 MB** on full 97,402-file index/worktree commands (vs `git`'s **27.3–27.6 MB**).
- **Lockstep subtree-OID pruning** in `src/diff.zig` delivers **2.24× faster** `diff --name-only` (`3.15 ms`) and **9.90× faster** `show HEAD` (`90.99 ms`, `-98.7%` RAM) than `git`.
- **Exact `mergeBase` early-exit** cut `merge-base HEAD~10 HEAD~50` by **20.0×** (`502.8 ms → 25.15 ms`, `-96.6%` RAM vs `git`).
- `git` remains faster on deep multi-merge commit-graph queries (`rev-list --left-right`) and full 97K-file stat walks because `git` uses a precomputed `.git/objects/info/commit-graph` binary index, multi-threaded `lstat`, and skips per-object SHA-1 verification during traversal.

---

## 3. Cumulative Optimization Gains (Baseline → Round 4, `fixture_repo`)

| Command (`ReleaseSafe`) | Baseline `Ir` | Round 4 `Ir` | `Ir` Reduction | `Ir` Speedup |
| --- | ---: | ---: | ---: | ---: |
| `describe` | 59,030,987,337 | **11,848,655** | **-99.98%** | **4,982×** |
| `for-each-ref` | 24,232,133,766 | **9,667,089** | **-99.96%** | **2,507×** |
| `fsck --full` | 19,082,664,745 | **36,563,988** | **-99.81%** | **522×** |
| `log` | 745,060,370 | **2,742,859** | **-99.63%** | **272×** |
| `status --porcelain -b` | 73,776,265 | **2,706,867** | **-96.33%** | **27.3×** |
