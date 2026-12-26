#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Build Sample-PGO (LLVM AutoFDO) optimized static ugit binaries via Zig 0.17.1."""
import argparse
from collections import defaultdict
import glob
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]

PROFILES = {
    'x86_64': ('x86_64-linux-musl', 'baseline'),
    'armv7': ('arm-linux-musleabihf', 'cortex_a7'),
}


def find_zig(explicit: str | None) -> str:
    if explicit:
        return explicit
    local = ROOT / '.scratch' / 'toolchain' / 'zig-x86_64-linux-0.17.1' / 'zig'
    if local.is_file():
        return str(local)
    return 'zig'


def extract_dwarf_decl_lines(sym_binary: Path) -> dict[str, int]:
    proc = subprocess.run(
        ['readelf', '--debug-dump=info', str(sym_binary)],
        capture_output=True,
        text=True,
        check=True,
    )
    fn_decl_line: dict[str, int] = {}
    in_sub = False
    cur_name: str | None = None
    cur_link: str | None = None
    cur_line: int | None = None
    for line in proc.stdout.splitlines():
        if 'DW_TAG_' in line:
            if in_sub and cur_line is not None:
                for key in (cur_link, cur_name):
                    if key and key not in fn_decl_line:
                        fn_decl_line[key] = cur_line
            in_sub = 'DW_TAG_subprogram' in line
            cur_name = cur_link = cur_line = None
        elif in_sub:
            if 'DW_AT_linkage_name' in line:
                cur_link = line.split(':')[-1].strip()
            elif 'DW_AT_name' in line and cur_name is None:
                cur_name = line.split(':')[-1].strip()
            elif 'DW_AT_decl_line' in line:
                try:
                    cur_line = int(line.split(':')[-1].strip())
                except ValueError:
                    pass
    if in_sub and cur_line is not None:
        for key in (cur_link, cur_name):
            if key and key not in fn_decl_line:
                fn_decl_line[key] = cur_line
    return fn_decl_line


def parse_callgrind_file(path: Path) -> dict[str, dict[int, int]]:
    per_fn: dict[str, dict[int, int]] = defaultdict(lambda: defaultdict(int))
    fn_map: dict[str, str] = {}
    cur_fn: str | None = None
    cur_line = 0
    in_inline = False
    in_call = False
    with path.open('r', encoding='utf-8', errors='replace') as fh:
        for raw in fh:
            s = raw.strip()
            if not s or s.startswith('#'):
                continue
            if s.startswith('fn='):
                rest = s[3:]
                match = re.match(r'\((\d+)\)\s*(.*)', rest)
                if match:
                    idx, name = match.group(1), match.group(2).strip()
                    if name:
                        fn_map[idx] = name
                    cur_fn = fn_map.get(idx)
                else:
                    cur_fn = rest.strip()
                cur_line = 0
                in_inline = False
                in_call = False
            elif s.startswith('fi='):
                in_inline = True
            elif s.startswith('fe='):
                in_inline = False
            elif s.startswith(('cfn=', 'calls=', 'cfl=', 'cob=')):
                in_call = True
            elif s[0].isdigit() or s[0] in '+-*':
                parts = s.split()
                if len(parts) < 2:
                    continue
                pos, cost_s = parts[0], parts[1]
                if pos == '*':
                    pass
                elif pos[0] == '+':
                    cur_line += int(pos[1:])
                elif pos[0] == '-':
                    cur_line -= int(pos[1:])
                else:
                    cur_line = int(pos)
                if in_call:
                    in_call = False
                    continue
                if cur_fn and not in_inline and cur_line > 0:
                    try:
                        cost = int(cost_s)
                    except ValueError:
                        continue
                    if cost > 0:
                        per_fn[cur_fn][cur_line] += cost
    return per_fn


def merge_callgrind_to_afdo(cg_files: list[Path], fn_decl_line: dict[str, int], afdo_out: Path) -> int:
    """Merge Callgrind files with equal normalized weight per workload so fast commands stay hot."""
    target_weight = 10_000_000.0
    merged: dict[str, dict[int, int]] = defaultdict(lambda: defaultdict(int))
    for cg_path in cg_files:
        per_fn = parse_callgrind_file(cg_path)
        total_ir = sum(sum(lines.values()) for lines in per_fn.values())
        if total_ir <= 0:
            continue
        scale = target_weight / float(total_ir)
        for fn, lines in per_fn.items():
            for ln, cnt in lines.items():
                scaled = max(1, int(round(cnt * scale)))
                merged[fn][ln] += scaled

    written = 0
    with afdo_out.open('w', encoding='utf-8') as out:
        for fn, lines in sorted(merged.items(), key=lambda kv: -sum(kv[1].values())):
            decl = fn_decl_line.get(fn)
            if decl is None:
                continue
            offsets: dict[int, int] = {}
            for ln, cnt in lines.items():
                if 0 <= ln - decl < 2000:
                    offsets[ln - decl] = offsets.get(ln - decl, 0) + cnt
            if not offsets:
                continue
            total = sum(offsets.values())
            head = offsets.get(0, max(1, min(offsets.values())))
            out.write(f'{fn}:{total}:{head}\n')
            for off in sorted(offsets):
                out.write(f' {off}: {offsets[off]}\n')
            written += 1
    return written


def compile_pgo(zig: str, bc_path: Path, afdo_path: Path, profile: str, opt_level: str, output_bin: Path) -> None:
    target, cpu = PROFILES[profile]
    obj_path = output_bin.with_suffix('.pgo.o')
    cc_cmd = [
        zig, 'cc',
        '-target', target,
        f'-{opt_level}',
        f'-fprofile-sample-use={afdo_path}',
        '-c', str(bc_path),
        '-o', str(obj_path),
    ]
    if profile == 'armv7':
        cc_cmd.append('-mcpu=cortex-a7')
    subprocess.run(cc_cmd, cwd=ROOT, check=True)

    zig_opt = '-Ofast' if opt_level in ('O2', 'O3') else '-Osmall'
    link_cmd = [
        zig, 'build-exe',
        str(obj_path),
        '-target', target,
        f'-mcpu={cpu}',
        zig_opt,
        '-fstrip',
        f'-femit-bin={output_bin}',
    ]
    subprocess.run(link_cmd, cwd=ROOT, check=True)
    obj_path.unlink(missing_ok=True)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description='Build Sample-PGO optimized static ugit binary')
    parser.add_argument('--profile', choices=sorted(PROFILES), default='x86_64')
    parser.add_argument('--opt', choices=('Os', 'O2', 'O3'), default='O3')
    parser.add_argument('--zig', default=None, help='Path to zig 0.17.1 executable')
    parser.add_argument('--work-dir', type=Path, default=ROOT / '.scratch' / 'pgo')
    parser.add_argument('--afdo', type=Path, default=None, help='Use an existing .afdo sample profile')
    parser.add_argument('--bc', type=Path, default=None, help='Use an existing pre-opt LLVM bitcode file')
    parser.add_argument('--sym', type=Path, default=None, help='Unstripped binary for DWARF decl_line extraction')
    parser.add_argument('--cg-glob', default=None, help='Glob of Callgrind .out files to convert to .afdo')
    parser.add_argument('--output', type=Path, required=True, help='Output static ELF binary path')
    args = parser.parse_args(argv)

    zig = find_zig(args.zig)
    args.work_dir.mkdir(parents=True, exist_ok=True)
    target, cpu = PROFILES[args.profile]

    bc_path = args.bc or (args.work_dir / f'ugit-preopt-{args.profile}.bc')
    sym_path = args.sym or (args.work_dir / f'ugit-sym-{args.profile}')
    if args.bc is None:
        zig_opt = '-Ofast' if args.opt in ('O2', 'O3') else '-Osmall'
        subprocess.run([
            zig, 'build-exe', 'src/main.zig',
            zig_opt, '-fno-strip',
            '-target', target, f'-mcpu={cpu}',
            '-fsanitize-c=trap',
            f'--verbose-llvm-bc={bc_path}',
            f'-femit-bin={sym_path}',
        ], cwd=ROOT, check=True)

    afdo_path = args.afdo or (args.work_dir / 'ugit-balanced.afdo')
    if args.afdo is None:
        cg_pattern = args.cg_glob or str(args.work_dir / 'cg' / '*.out')
        cg_files = [Path(p) for p in sorted(glob.glob(cg_pattern))]
        if not cg_files:
            raise SystemExit(f'no Callgrind files matched {cg_pattern}')
        decl_lines = extract_dwarf_decl_lines(sym_path)
        count = merge_callgrind_to_afdo(cg_files, decl_lines, afdo_path)
        print(f'generated {afdo_path} ({count} functions from {len(cg_files)} profiles)')

    args.output.parent.mkdir(parents=True, exist_ok=True)
    compile_pgo(zig, bc_path, afdo_path, args.profile, args.opt, args.output)
    print(f'built PGO binary: {args.output} ({args.output.stat().st_size} bytes)')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
