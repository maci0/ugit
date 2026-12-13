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
| `show --stat --patch --no-color HEAD` | **66.49 ms** | 883.63 ms | **13.29×** | **4.40 MB** | 294.30 MB | **-98.5%** |
| `show-ref --tags` | **2.63 ms** | 22.37 ms | **8.51×** | **1.58 MB** | 136.40 MB | **-98.8%** |
| `merge-base HEAD~10 HEAD~50` | **2.62 ms** | 9.43 ms | **3.60×** | **1.70 MB** | 41.42 MB | **-95.9%** |
| `merge-base --is-ancestor HEAD~100 HEAD` | **2.15 ms** | 7.55 ms | **3.51×** | **1.58 MB** | 23.57 MB | **-93.3%** |
| `symbolic-ref --quiet HEAD` | **1.24 ms** | 3.83 ms | **3.08×** | **1.20 MB** | 1.38 MB | **-12.5%** |
| `rev-parse HEAD` | **1.26 ms** | 3.87 ms | **3.07×** | **1.20 MB** | 1.66 MB | **-27.4%** |
| `diff --name-only HEAD~1..HEAD` | **2.74 ms** | 7.35 ms | **2.68×** | **1.70 MB** | 6.29 MB | **-72.9%** |
| `cat-file -t HEAD` | **1.77 ms** | 4.62 ms | **2.62×** | **1.33 MB** | 2.43 MB | **-45.3%** |
| `tag` (list all kernel tags) | **2.47 ms** | 5.01 ms | **2.03×** | **1.45 MB** | 1.75 MB | **-17.1%** |
| `log --oneline -n 50` | **6.29 ms** | 11.61 ms | **1.85×** | **2.45 MB** | 33.91 MB | **-92.8%** |
| `ls-files` (97,402 files) | **31.50 ms** | 38.89 ms | **1.23×** | **11.33 MB** | 27.32 MB | **-58.5%** |
| `log --oneline -n 500` | 37.68 ms | 37.01 ms | 0.98× | **3.70 MB** | 151.09 MB | **-97.5%** |
| `rev-list --left-right --count HEAD~100...HEAD` | 29.70 ms | 22.25 ms | 0.75× | **2.20 MB** | 91.12 MB | **-97.6%** |
| `ls-tree -r --name-only HEAD` (97,402 files) | 156.24 ms | 107.23 ms | 0.69× | **3.83 MB** | 216.10 MB | **-98.2%** |
| `status --porcelain -b` (97,402 files) | 598.17 ms | 395.37 ms | 0.66× | **18.95 MB** | 27.58 MB | **-31.3%** |
| `diff HEAD~1..HEAD` | 40.91 ms | 25.01 ms | 0.61× | **4.00 MB** | 11.68 MB | **-65.7%** |
| `diff --shortstat HEAD~1..HEAD` | 41.61 ms | 23.19 ms | 0.56× | **4.00 MB** | 9.96 MB | **-59.8%** |

### Key Takeaways on the Linux Kernel
- **17/17 Linux kernel commands use less peak RSS than system `git`** (**-12.5% to -98.8% less RAM**) and **11/17 are faster in wall time than `git`** (up to **13.29× faster**).
- **Pure-Zig unrolled FIPS 180-4 SHA-1 (`src/sha1.zig`) + 16-byte SIMD `@Vector(16, u32)` Adler-32 (`src/zlib.zig`)** pushed `show --stat --patch HEAD` to **66.49 ms** (**13.29× faster than `git`**), `log --oneline -n 50` to **6.29 ms** (**1.85× faster than `git`**), `log --oneline -n 500` to **37.68 ms** (`0.98×` vs `git`), `ls-tree -r` to **156.24 ms** (2× faster than R8), and `diff HEAD~1..HEAD` to **40.91 ms**.
- **Uniform SHA-1 interpolation search + zero-syscall same-page bracketing + largest-pack-first ordering** (`src/pack.zig`, `src/commit_graph.zig`) cut `ls-tree -r` `preadv` syscalls by >2× and accelerated `diff --name-only` to **2.74 ms** (**2.68× faster than `git`**).
- **Direct `u32` commit-graph index walks + generation-ordered `merge-base` + 512 KiB `CDAT`/`OIDL` page cache** deliver **2.62 ms** `merge-base` (**3.60× faster than `git`**) and **2.15 ms** `merge-base --is-ancestor` (**3.51× faster than `git`**).
- **Single-pass unified `status` directory walk + `.git/index` `TREE` cache-tree root OID fast path** cut `status --porcelain -b` (97,402 files) by **~500 ms** (`1,086.6 ms → 598.17 ms`, `-31.3%` RAM vs `git`).

---

## 3. Cumulative Optimization Gains (Baseline → Round 4, `fixture_repo`)

| Command (`ReleaseSafe`) | Baseline `Ir` | Round 4 `Ir` | `Ir` Reduction | `Ir` Speedup |
| --- | ---: | ---: | ---: | ---: |
| `describe` | 59,030,987,337 | **11,848,655** | **-99.98%** | **4,982×** |
| `for-each-ref` | 24,232,133,766 | **9,667,089** | **-99.96%** | **2,507×** |
| `fsck --full` | 19,082,664,745 | **36,563,988** | **-99.81%** | **522×** |
| `log` | 745,060,370 | **2,742,859** | **-99.63%** | **272×** |
| `status --porcelain -b` | 73,776,265 | **2,706,867** | **-96.33%** | **27.3×** |
