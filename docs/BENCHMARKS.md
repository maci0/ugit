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
| `show --stat --patch --no-color HEAD` | **74.59 ms** | 897.19 ms | **12.03×** | **4.40 MB** | 294.49 MB | **-98.5%** |
| `show-ref --tags` | **2.85 ms** | 22.85 ms | **8.03×** | **1.57 MB** | 136.38 MB | **-98.8%** |
| `merge-base HEAD~10 HEAD~50` | **2.70 ms** | 9.73 ms | **3.60×** | **1.70 MB** | 41.77 MB | **-95.9%** |
| `merge-base --is-ancestor HEAD~100 HEAD` | **2.36 ms** | 7.95 ms | **3.37×** | **1.57 MB** | 23.52 MB | **-93.3%** |
| `symbolic-ref --quiet HEAD` | **1.47 ms** | 4.54 ms | **3.10×** | **1.20 MB** | 1.38 MB | **-12.8%** |
| `rev-parse HEAD` | **1.46 ms** | 4.21 ms | **2.90×** | **1.20 MB** | 1.66 MB | **-27.6%** |
| `cat-file -t HEAD` | **1.81 ms** | 4.63 ms | **2.55×** | **1.32 MB** | 2.43 MB | **-45.5%** |
| `diff --name-only HEAD~1..HEAD` | **3.06 ms** | 6.65 ms | **2.17×** | **1.70 MB** | 6.29 MB | **-73.0%** |
| `tag` (list all kernel tags) | **2.79 ms** | 5.37 ms | **1.92×** | **1.45 MB** | 1.75 MB | **-17.4%** |
| `log --oneline -n 50` | **7.83 ms** | 11.81 ms | **1.51×** | **2.45 MB** | 33.46 MB | **-92.7%** |
| `ls-files` (97,402 files) | **39.59 ms** | 40.75 ms | **1.03×** | **11.32 MB** | 27.32 MB | **-58.6%** |
| `log --oneline -n 500` | 39.05 ms | 37.70 ms | 0.97× | **3.70 MB** | 150.46 MB | **-97.5%** |
| `rev-list --left-right --count HEAD~100...HEAD` | 28.30 ms | 21.89 ms | 0.77× | **2.20 MB** | 91.12 MB | **-97.6%** |
| `status --porcelain -b` (97,402 files) | 586.89 ms | 396.64 ms | 0.68× | **18.95 MB** | 27.58 MB | **-31.3%** |
| `ls-tree -r --name-only HEAD` (97,402 files) | 172.98 ms | 110.66 ms | 0.64× | **3.82 MB** | 216.24 MB | **-98.2%** |
| `diff HEAD~1..HEAD` | 45.82 ms | 25.25 ms | 0.55× | **4.00 MB** | 11.69 MB | **-65.8%** |
| `diff --shortstat HEAD~1..HEAD` | 45.65 ms | 22.90 ms | 0.50× | **3.99 MB** | 10.00 MB | **-60.1%** |

### Key Takeaways on the Linux Kernel
- **17/17 Linux kernel commands use less peak RSS than system `git`** (**-12.8% to -98.8% less RAM**) and **11/17 are faster in wall time than `git`** (up to **12.03× faster**).
- **Uniform SHA-1 interpolation search + zero-syscall same-page bracketing + largest-pack-first ordering** (`src/pack.zig`, `src/commit_graph.zig`) cut `ls-tree -r --name-only HEAD` by **135 ms** (`308.37 ms → 172.98 ms`, `-98.2%` RAM) and `log --oneline -n 500` to **39.05 ms** (`0.97×` vs `git`, `-97.5%` RAM).
- **Reusable `compressed_scratch` + `zlib.inflateExact`** eliminated the `std.compress.flate.Decompress` fallback on large blobs, accelerating `show --stat --patch HEAD` to **74.59 ms** (**12.03× faster than `git`**, `-98.5%` RAM) and cutting `diff HEAD~1..HEAD` Callgrind `Ir` by **-27.9%**.
- **Direct `u32` commit-graph index walks + generation-ordered `merge-base` + 512 KiB `CDAT`/`OIDL` page cache** deliver **2.70 ms** `merge-base` (**3.60× faster than `git`**) and **2.36 ms** `merge-base --is-ancestor` (**3.37× faster than `git`**).
- **Single-pass unified `status` directory walk + `.git/index` `TREE` cache-tree root OID fast path** cut `status --porcelain -b` (97,402 files) by **500 ms** (`1,086.6 ms → 586.89 ms`, `-31.3%` RAM vs `git`).

---

## 3. Cumulative Optimization Gains (Baseline → Round 4, `fixture_repo`)

| Command (`ReleaseSafe`) | Baseline `Ir` | Round 4 `Ir` | `Ir` Reduction | `Ir` Speedup |
| --- | ---: | ---: | ---: | ---: |
| `describe` | 59,030,987,337 | **11,848,655** | **-99.98%** | **4,982×** |
| `for-each-ref` | 24,232,133,766 | **9,667,089** | **-99.96%** | **2,507×** |
| `fsck --full` | 19,082,664,745 | **36,563,988** | **-99.81%** | **522×** |
| `log` | 745,060,370 | **2,742,859** | **-99.63%** | **272×** |
| `status --porcelain -b` | 73,776,265 | **2,706,867** | **-96.33%** | **27.3×** |
