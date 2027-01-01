#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Compare two ugit binaries through complete GC runs in disposable repositories.

Run python scripts/bench_gc.py BASELINE CANDIDATE. Each timed sample sums the
command runtimes needed to pack all objects. Setup, loose file enumeration and
Git verification are outside the timed region. Files have independent inodes.
"""
import argparse
import hashlib
import os
from resource import RUSAGE_CHILDREN, getrusage
from typing import NamedTuple
from pathlib import Path
from statistics import median
import subprocess
import tempfile
from time import perf_counter_ns
import zlib

ROOT = Path(__file__).resolve().parents[1]
CASES = {
    'tiny': (7000, 128),
    'small-source': (3000, 2048),
    'small-revisions': (4096, 2048),
    'small-random': (4096, 2048),
    'random': (1024, 32768),
    'related': (1024, 32768),
    'shared-edges': (1024, 32768),
    'revisions': (1024, 32768),
    'shifted': (1024, 32768),
    'wide-shift': (1024, 32768),
    'resized': (1024, 32768),
    'repetitive': (800, 153600),
}


def fixture(case: str) -> dict[str, bytes]:
    count, size = CASES[case]
    common = hashlib.shake_128(b'gc fixture').digest(size - 8)
    source = b''
    if case in ('small-source', 'small-revisions', 'revisions', 'shifted', 'wide-shift', 'resized'):
        source = b'\n'.join(p.read_bytes() for p in sorted((ROOT / 'src').glob('*.zig')))
        if len(source) < size:
            raise RuntimeError('insufficient source text')
    objects = {}
    for index in range(count):
        prefix = index.to_bytes(8, 'little')
        if case == 'small-source':
            start = index * (len(source) - size) // (count - 1)
            data = prefix + source[start:start + size - len(prefix)]
        elif case == 'shared-edges':
            # Matching edges and midpoint with a replacement larger than the initial delta budget.
            quarter = size // 4
            data = common[:quarter] + hashlib.shake_128(prefix).digest(quarter) + common[2 * quarter - 8:]
        elif case == 'related':
            data = prefix + common
        elif case in ('small-revisions', 'revisions', 'shifted', 'wide-shift', 'resized'):
            # Interleave revisions of 64 source excerpts.
            start = (index % 64) * (len(source) - size) // 63
            excerpt = source[start:start + size]
            middle = size // 2
            if case == 'resized':
                revision = index // 64
                split = 7 * size // 8
                data = b' ' * revision + excerpt[:split] + b'\n' * revision + excerpt[split:]
            elif case in ('shifted', 'wide-shift'):
                offset = index // 64 + 1
                left, right = (middle, 3 * size // 4) if case == 'shifted' else (size // 8, 7 * size // 8)
                data = (excerpt[:left] + b' ' * offset + excerpt[left:right]
                        + excerpt[right + offset:])
            else:
                data = excerpt[:middle] + f'{index:08d}'.encode() + excerpt[middle + 8:]
        elif case == 'repetitive':
            data = prefix + bytes(size - 8)
        else:
            data = hashlib.shake_128(prefix).digest(size)
        raw = f'blob {len(data)}\0'.encode() + data
        objects[hashlib.sha1(raw).hexdigest()] = zlib.compress(raw)
    if len(objects) != count:
        raise RuntimeError('duplicate fixture object')
    return objects


class Sample(NamedTuple):
    wall_ms: float
    cpu_ms: float
    passes: int
    pack_bytes: int


def child_cpu() -> float:
    usage = getrusage(RUSAGE_CHILDREN)
    return usage.ru_utime + usage.ru_stime


def measure(binary: Path, parent: Path, objects: dict[str, bytes]) -> Sample:
    with tempfile.TemporaryDirectory(dir=parent) as directory:
        repo = Path(directory)
        env = {k: v for k, v in os.environ.items() if not k.startswith('GIT_')}
        env.update(GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL=os.devnull,
                   GIT_CEILING_DIRECTORIES=str(parent), LC_ALL='C')
        subprocess.run(['git', 'init', '-q', '--object-format=sha1', repo], env=env, check=True)
        store = repo / '.git/objects'
        shards = [store / f'{i:02x}' for i in range(256)]
        for shard in shards:
            shard.mkdir()
        for oid, compressed in objects.items():
            (store / oid[:2] / oid[2:]).write_bytes(compressed)
        elapsed = 0
        cpu = 0.0
        remaining = len(objects)
        for passes in range(1, 17):
            cpu_start = child_cpu()
            start = perf_counter_ns()
            subprocess.run([binary, '-C', repo, '-c', 'gc.auto=1', 'gc', '--auto'],
                           env=env, check=True)
            elapsed += perf_counter_ns() - start
            cpu += child_cpu() - cpu_start
            loose = sum(1 for shard in shards for _ in shard.iterdir())
            if not loose:
                break
            if loose >= remaining:
                raise RuntimeError(f'{binary} left {loose} loose objects without progress')
            remaining = loose
        else:
            raise RuntimeError('GC did not finish within 16 passes')

        found = set()
        for idx in (store / 'pack').glob('*.idx'):
            report = subprocess.check_output(['git', '-C', repo, 'verify-pack', '-v', idx], env=env)
            found.update(line.split()[0].decode() for line in report.splitlines() if b' blob ' in line)
        if found != objects.keys():
            raise RuntimeError(f'{binary} produced an unexpected object set')
        pack_bytes = sum(p.stat().st_size for p in (store / 'pack').glob('*.pack'))
        return Sample(elapsed / 1e6, cpu * 1000, passes, pack_bytes)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('baseline', type=Path)
    parser.add_argument('candidate', type=Path)
    parser.add_argument('--runs', type=int, default=5)
    parser.add_argument('--cpus', type=int, help='pin both binaries to the first N allowed CPUs on Linux')
    parser.add_argument('--case', choices=CASES, action='append')
    args = parser.parse_args()
    if args.runs < 1:
        parser.error('--runs must be positive')
    if args.cpus is not None:
        if not hasattr(os, 'sched_getaffinity') or not hasattr(os, 'sched_setaffinity'):
            parser.error('--cpus requires CPU affinity support')
        allowed = sorted(os.sched_getaffinity(0))
        if not 1 <= args.cpus <= len(allowed):
            parser.error(f'--cpus must be between 1 and {len(allowed)}')
        os.sched_setaffinity(0, allowed[:args.cpus])
        print(f'CPU affinity: {sorted(os.sched_getaffinity(0))}', flush=True)
    parent = ROOT / '.scratch'
    parent.mkdir(exist_ok=True)
    binaries = [args.baseline.resolve(strict=True), args.candidate.resolve(strict=True)]
    for label, binary in zip(('baseline', 'candidate'), binaries):
        print(f'{label} SHA-256 {hashlib.sha256(binary.read_bytes()).hexdigest()}', flush=True)
    for case in args.case or CASES:
        objects = fixture(case)
        samples: list[list[Sample]] = [[], []]
        for run in range(args.runs):
            for i in (run % 2, 1 - run % 2):
                samples[i].append(measure(binaries[i], parent, objects))
        before, after = [median(s.wall_ms for s in group) for group in samples]
        print(f'{case}  {before:.2f} -> {after:.2f} ms  {before / after:.2f}x', flush=True)
        for label, group in zip(('baseline', 'candidate'), samples):
            print(f'  {label}  median CPU {median(s.cpu_ms for s in group):.2f} ms  '
                  f'median passes {median(s.passes for s in group):g}  '
                  f'median pack bytes {median(s.pack_bytes for s in group):,.0f}', flush=True)


if __name__ == '__main__':
    main()
