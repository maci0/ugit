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
| `show --stat --patch ... HEAD` | **92.51 ms** | 911.78 ms | **9.86×** | **3.86 MB** | 300.09 MB | **-98.7%** |
| `show-ref --tags` | **2.48 ms** | 11.00 ms | **4.43×** | **1.21 MB** | 176.96 MB | **-99.3%** |
| `rev-parse HEAD` | **1.22 ms** | 3.82 ms | **3.14×** | **0.83 MB** | 1.66 MB | **-49.8%** |
| `cat-file -t HEAD` | **1.39 ms** | 4.18 ms | **3.01×** | **0.96 MB** | 2.73 MB | **-65.0%** |
| `symbolic-ref --quiet HEAD` | **1.23 ms** | 3.64 ms | **2.96×** | **0.83 MB** | 1.38 MB | **-39.5%** |
| `diff --name-only HEAD~1..HEAD` | **2.83 ms** | 6.55 ms | **2.31×** | **1.35 MB** | 9.49 MB | **-85.8%** |
| `tag` (list all kernel tags) | **2.33 ms** | 4.75 ms | **2.04×** | **1.21 MB** | 1.75 MB | **-31.2%** |
| `log --oneline -n 50` | **8.41 ms** | 9.76 ms | **1.16×** | **1.52 MB** | 61.27 MB | **-97.5%** |
| `log --oneline -n 500` | 39.53 ms | 25.54 ms | 0.65× | **2.14 MB** | 215.84 MB | **-99.0%** |
| `diff HEAD~1..HEAD` | 55.68 ms | 26.03 ms | 0.47× | **3.34 MB** | 16.64 MB | **-79.9%** |
| `diff --shortstat HEAD~1..HEAD` | 56.57 ms | 24.25 ms | 0.43× | **3.33 MB** | 14.45 MB | **-76.9%** |
| `ls-files` (97,402 files) | 120.73 ms | 38.27 ms | 0.32× | **23.58 MB** | 27.31 MB | **-13.6%** |
| `status --porcelain -b` (97,402 files) | 1,257.44 ms | 392.70 ms | 0.31× | 27.89 MB | 27.56 MB | +1.2% |
| `ls-tree -r --name-only HEAD` (97,402 files) | 302.04 ms | 90.54 ms | 0.30× | **2.44 MB** | 218.73 MB | **-98.9%** |
| `merge-base --is-ancestor HEAD~100 HEAD` | 26.48 ms | 7.20 ms | 0.27× | **1.71 MB** | 44.07 MB | **-96.1%** |
| `rev-list --left-right --count HEAD~100...HEAD` | 521.12 ms | 13.07 ms | 0.03× | **3.33 MB** | 91.50 MB | **-96.4%** |
| `merge-base HEAD~10 HEAD~50` | 502.82 ms | 6.93 ms | 0.01× | **3.58 MB** | 65.42 MB | **-94.5%** |

### Key Takeaways on the Linux Kernel
- **Seeked `.idx` fanout lookup + 64 KiB sliding `.pack` window** keeps `ugit`'s peak RSS at **0.83–3.86 MB** on a **2.4 GB** pack repository (vs `git`'s **61–300 MB** when mapping the 236 MB `.idx` and packfiles — up to **99.3% less RAM**).
- **Lockstep subtree-OID pruning** in `src/diff.zig` drops `diff --name-only HEAD~1..HEAD` to **2.83 ms** (2.31× faster than `git`) and `show HEAD` to **92.51 ms** (9.86× faster than `git`, 98.7% less RAM).
- `git` remains faster on deep multi-merge commit-graph queries (`merge-base`, `rev-list --left-right`) because `git` uses a precomputed `.git/objects/info/commit-graph` binary index and skips per-object SHA-1 verification during traversal.

---

## 3. Cumulative Optimization Gains (Baseline → Round 4, `fixture_repo`)

| Command (`ReleaseSafe`) | Baseline `Ir` | Round 4 `Ir` | `Ir` Reduction | `Ir` Speedup |
| --- | ---: | ---: | ---: | ---: |
| `describe` | 59,030,987,337 | **11,848,655** | **-99.98%** | **4,982×** |
| `for-each-ref` | 24,232,133,766 | **9,667,089** | **-99.96%** | **2,507×** |
| `fsck --full` | 19,082,664,745 | **36,563,988** | **-99.81%** | **522×** |
| `log` | 745,060,370 | **2,742,859** | **-99.63%** | **272×** |
| `status --porcelain -b` | 73,776,265 | **2,706,867** | **-96.33%** | **27.3×** |
