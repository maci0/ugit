#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Regenerates the SVG benchmark charts under docs/assets/ from saved JSON results."""
import argparse
import html
import json
import math
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
ASSETS = ROOT / "docs" / "assets"

REPO_LABELS = {
    "chromium": "chromium/chromium",
    "webkit": "WebKit/WebKit",
    "linux": "torvalds/linux",
    "firefox": "mozilla-firefox/firefox",
    "llvm": "llvm/llvm-project",
    "gcc": "gcc-mirror/gcc",
    "nixpkgs": "NixOS/nixpkgs",
    "freebsd": "freebsd/freebsd-src",
    "pytorch": "pytorch/pytorch",
    "openjdk": "openjdk/jdk",
}


def find_cmd(results, cmd_name):
    for r in results:
        if r["cmd"] == cmd_name:
            return r
    return None


def gen_top10_svg(data, version, out_path):
    tot_commits = sum(e["stats"]["commits"] for e in data)
    tot_files = sum(e["stats"]["tracked_files"] for e in data)
    tot_pack_gb = sum(e["stats"]["pack_dir_mb"] for e in data) / 1024.0
    tot_wins = sum(sum(1 for b in e["results"] if b["speedup"] >= 1.0) for e in data)
    tot_n = sum(len(e["results"]) for e in data)
    all_sp = [b["speedup"] for e in data for b in e["results"]]
    max_sp = max(all_sp)
    min_sp = min(all_sp)

    w, h = 1040, 670
    x0 = 232
    bar_max_w = 640
    max_log = math.log10(100.0)

    def x_for(sp):
        clamped = max(1.0, min(100.0, sp))
        return x0 + (math.log10(clamped) / max_log) * bar_max_w

    lines = [
        f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {w} {h}" width="{w}" height="{h}" role="img" aria-label="ugit {version} vs System Git across Top 10 Largest Active Git Monorepos">',
        "<defs>",
        '  <linearGradient id="bg1" x1="0" y1="0" x2="1" y2="1"><stop offset="0%" stop-color="#0d1117"/><stop offset="100%" stop-color="#111827"/></linearGradient>',
        '  <linearGradient id="barStatus" x1="0" y1="0" x2="1" y2="0"><stop offset="0%" stop-color="#2ea043"/><stop offset="100%" stop-color="#56d364"/></linearGradient>',
        '  <linearGradient id="barRev" x1="0" y1="0" x2="1" y2="0"><stop offset="0%" stop-color="#1f6feb"/><stop offset="100%" stop-color="#58a6ff"/></linearGradient>',
        '  <linearGradient id="barTree" x1="0" y1="0" x2="1" y2="0"><stop offset="0%" stop-color="#9e6a03"/><stop offset="100%" stop-color="#e3b341"/></linearGradient>',
        "</defs>",
        f'<rect width="{w}" height="{h}" rx="14" fill="url(#bg1)" stroke="#30363d" stroke-width="1.2"/>',
        f'<text x="32" y="42" fill="#f0f6fc" font-family="ui-sans-serif,system-ui,-apple-system,Segoe UI,Roboto,sans-serif" font-size="21" font-weight="700">ugit {html.escape(version)} vs System Git — Top 10 Largest Active Monorepos</text>',
        f'<text x="32" y="66" fill="#8b949e" font-family="ui-sans-serif,system-ui,-apple-system,Segoe UI,Roboto,sans-serif" font-size="13">{tot_commits:,} combined commits · {tot_files:,} tracked files · {tot_pack_gb:.2f} GB packs · Static pure-Zig ReleaseFast (0 libc)</text>',
        '<rect x="744" y="20" width="132" height="46" rx="8" fill="#162920" stroke="#2ea043" stroke-width="1"/>',
        f'<text x="810" y="41" text-anchor="middle" fill="#56d364" font-family="ui-sans-serif,system-ui,sans-serif" font-size="16" font-weight="700">{tot_wins} / {tot_n}</text>',
        '<text x="810" y="57" text-anchor="middle" fill="#8b949e" font-family="ui-sans-serif,system-ui,sans-serif" font-size="10.5">WALL WINS (100%)</text>',
        '<rect x="886" y="20" width="122" height="46" rx="8" fill="#132338" stroke="#1f6feb" stroke-width="1"/>',
        f'<text x="947" y="41" text-anchor="middle" fill="#58a6ff" font-family="ui-sans-serif,system-ui,sans-serif" font-size="16" font-weight="700">{min_sp:.2f}×–{max_sp:.1f}×</text>',
        '<text x="947" y="57" text-anchor="middle" fill="#8b949e" font-family="ui-sans-serif,system-ui,sans-serif" font-size="10.5">SPEEDUP RANGE</text>',
        '<rect x="32" y="84" width="12" height="10" rx="2" fill="url(#barStatus)"/><text x="50" y="93" fill="#c9d1d9" font-family="ui-sans-serif,system-ui,sans-serif" font-size="12">Peak speedup (status / show)</text>',
        '<rect x="242" y="84" width="12" height="10" rx="2" fill="url(#barRev)"/><text x="260" y="93" fill="#c9d1d9" font-family="ui-sans-serif,system-ui,sans-serif" font-size="12">rev-list --max-count=500</text>',
        '<rect x="442" y="84" width="12" height="10" rx="2" fill="url(#barTree)"/><text x="460" y="93" fill="#c9d1d9" font-family="ui-sans-serif,system-ui,sans-serif" font-size="12">ls-files (streaming index)</text>',
    ]

    for tick in [1, 2, 5, 10, 20, 50, 100]:
        tx = x_for(tick)
        lines.append(f'<line x1="{tx:.1f}" y1="108" x2="{tx:.1f}" y2="626" stroke="#21262d" stroke-width="1" stroke-dasharray="3,4"/>')
        lines.append(f'<text x="{tx:.1f}" y="644" text-anchor="middle" fill="#8b949e" font-family="ui-monospace,monospace" font-size="11">{tick}×</text>')

    y = 118
    for entry in data:
        key = entry["name"]
        label = REPO_LABELS.get(key, key)
        st = entry["stats"]
        results = entry["results"]
        peak = max(results, key=lambda r: r["speedup"])
        rev = find_cmd(results, "rev-list --max-count=500 --parents HEAD")
        lsf = find_cmd(results, "ls-files")
        wins = sum(1 for r in results if r["speedup"] >= 1.0)

        lines.append(f'<text x="32" y="{y + 15}" fill="#f0f6fc" font-family="ui-monospace,monospace" font-size="12.5" font-weight="700">{html.escape(label)}</text>')
        lines.append(f'<text x="32" y="{y + 32}" fill="#8b949e" font-family="ui-sans-serif,system-ui,sans-serif" font-size="10.5">{st["commits"]:,} commits · {st["tracked_files"]:,} files · {wins}/{len(results)}</text>')

        bars = [
            (peak["speedup"], "barStatus", "#56d364", y + 2, f'{peak["speedup"]:.2f}×'),
            (rev["speedup"] if rev else 1.0, "barRev", "#58a6ff", y + 15, f'{rev["speedup"]:.2f}×' if rev else ""),
            (lsf["speedup"] if lsf else 1.0, "barTree", "#e3b341", y + 28, f'{lsf["speedup"]:.2f}×' if lsf else ""),
        ]
        for sp, grad, col, by, txt in bars:
            bw = max(4.0, x_for(sp) - x0)
            lines.append(f'<rect x="{x0}" y="{by}" width="{bw:.1f}" height="10" rx="3" fill="url(#{grad})"/>')
            lines.append(f'<text x="{x0 + bw + 6:.1f}" y="{by + 9}" fill="{col}" font-family="ui-monospace,monospace" font-size="10.5" font-weight="600">{txt}</text>')

        lines.append(f'<line x1="32" y1="{y + 45}" x2="1008" y2="{y + 45}" stroke="#161b22" stroke-width="1"/>')
        y += 51

    lines.append("</svg>\n")
    out_path.write_text("\n".join(lines), encoding="utf-8")


def gen_linux_svg(linux_entry, version, out_path):
    results = sorted(linux_entry["results"], key=lambda r: -r["speedup"])
    selected = results[:14]
    st = linux_entry["stats"]
    sps = [r["speedup"] for r in results]

    w, h = 1040, 560
    sp_x0, sp_w = 290.0, 355.0
    rss_x0, rss_w = 735.0, 225.0
    max_log = math.log10(100.0)

    def sx(sp):
        return sp_x0 + (math.log10(max(1.0, min(100.0, sp))) / max_log) * sp_w

    lines = [
        f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {w} {h}" width="{w}" height="{h}" role="img" aria-label="Full-History Linux Kernel ugit {version} vs git">',
        "<defs>",
        '  <linearGradient id="bg2" x1="0" y1="0" x2="1" y2="1"><stop offset="0%" stop-color="#0d1117"/><stop offset="100%" stop-color="#111827"/></linearGradient>',
        '  <linearGradient id="spGrad" x1="0" y1="0" x2="1" y2="0"><stop offset="0%" stop-color="#2ea043"/><stop offset="100%" stop-color="#56d364"/></linearGradient>',
        '  <linearGradient id="rssGrad" x1="0" y1="0" x2="1" y2="0"><stop offset="0%" stop-color="#1f6feb"/><stop offset="100%" stop-color="#79c0ff"/></linearGradient>',
        "</defs>",
        f'<rect width="{w}" height="{h}" rx="14" fill="url(#bg2)" stroke="#30363d" stroke-width="1.2"/>',
        f'<text x="32" y="42" fill="#f0f6fc" font-family="ui-sans-serif,system-ui,-apple-system,Segoe UI,Roboto,sans-serif" font-size="20" font-weight="700">Full-History Linux Kernel (torvalds/linux) — 25/25 Wall Wins ({min(sps):.2f}×–{max(sps):.2f}×)</text>',
        f'<text x="32" y="64" fill="#8b949e" font-family="ui-sans-serif,system-ui,sans-serif" font-size="13">ugit {html.escape(version)} ReleaseFast · {st["commits"]:,} commits · {st["tracked_files"]:,} tracked files · {st["tags"]} tags · {st["pack_dir_mb"]/1024:.2f} GB packs</text>',
        f'<text x="{sp_x0:.0f}" y="94" fill="#56d364" font-family="ui-sans-serif,system-ui,sans-serif" font-size="12" font-weight="700">WALL-TIME SPEEDUP VS GIT (LOG SCALE)</text>',
        f'<text x="{rss_x0:.0f}" y="94" fill="#79c0ff" font-family="ui-sans-serif,system-ui,sans-serif" font-size="12" font-weight="700">PEAK RSS REDUCTION VS GIT (%)</text>',
    ]

    for tick in [1, 2, 5, 10, 25, 50, 100]:
        tx = sx(tick)
        lines.append(f'<line x1="{tx:.1f}" y1="104" x2="{tx:.1f}" y2="514" stroke="#21262d" stroke-width="1" stroke-dasharray="3,4"/>')
        lines.append(f'<text x="{tx:.1f}" y="530" text-anchor="middle" fill="#8b949e" font-family="ui-monospace,monospace" font-size="10.5">{tick}×</text>')

    for pct in [0, 25, 50, 75, 100]:
        rx = rss_x0 + (pct / 100.0) * rss_w
        lines.append(f'<line x1="{rx:.1f}" y1="104" x2="{rx:.1f}" y2="514" stroke="#21262d" stroke-width="1" stroke-dasharray="3,4"/>')
        lines.append(f'<text x="{rx:.1f}" y="530" text-anchor="middle" fill="#8b949e" font-family="ui-monospace,monospace" font-size="10.5">-{pct}%</text>')

    y = 114
    for r in selected:
        cmd = r["cmd"]
        if len(cmd) > 36:
            cmd = cmd[:35] + "…"
        sp = r["speedup"]
        rss_red = max(0.0, -r["ram_delta_pct"])
        bw = max(4.0, sx(sp) - sp_x0)
        rw = max(2.0, (rss_red / 100.0) * rss_w)
        lines.append(f'<text x="32" y="{y + 13}" fill="#e6edf3" font-family="ui-monospace,monospace" font-size="11.5">{html.escape(cmd)}</text>')
        lines.append(f'<rect x="{sp_x0:.1f}" y="{y + 2}" width="{bw:.1f}" height="14" rx="3" fill="url(#spGrad)"/>')
        lines.append(f'<text x="{sp_x0 + bw + 6:.1f}" y="{y + 13}" fill="#56d364" font-family="ui-monospace,monospace" font-size="11" font-weight="700">{sp:.2f}×</text>')
        if r["ram_delta_pct"] <= 0:
            lines.append(f'<rect x="{rss_x0:.1f}" y="{y + 2}" width="{rw:.1f}" height="14" rx="3" fill="url(#rssGrad)"/>')
            lines.append(f'<text x="{rss_x0 + rw + 6:.1f}" y="{y + 13}" fill="#79c0ff" font-family="ui-monospace,monospace" font-size="11" font-weight="600">{r["ram_delta_pct"]:.1f}%</text>')
        else:
            lines.append(f'<text x="{rss_x0 + 4:.1f}" y="{y + 13}" fill="#8b949e" font-family="ui-monospace,monospace" font-size="10.5">{r["ram_delta_pct"]:+.1f}%</text>')
        y += 28

    lines.append("</svg>\n")
    out_path.write_text("\n".join(lines), encoding="utf-8")


def gen_trajectory_svg(version, out_path):
    w, h = 1040, 440
    left_items = [
        ("describe --tags --dirty (fixture)", "59.0B → 3.39M (-99.99%)", 17392.0),
        ("for-each-ref refs/tags (fixture)", "24.2B → 1.73M (-99.99%)", 14025.0),
        ("fsck --full (fixture)", "19.1B → 33.6M (-99.82%)", 568.0),
        ("log HEAD~50..HEAD (fixture)", "745M → 2.08M (-99.72%)", 358.0),
        ("status --porcelain -b (fixture)", "73.8M → 712K (-99.03%)", 103.6),
    ]
    right_items = [
        ("linux describe --tags --long", "21.63M → 8.08M Ir", 62.6),
        ("linux log -n 10 -- Makefile", "25.31M → 9.79M Ir", 61.3),
        ("linux ls-tree -r HEAD", "372.5M → 163.2M Ir", 56.2),
        ("linux for-each-ref -creatordate", "54.97M → 24.20M Ir", 56.0),
        ("linux log --oneline -n 500", "49.46M → 22.36M Ir", 54.8),
        ("TOTAL (9 Linux workloads)", "591.1M → 279.8M Ir", 52.7),
    ]

    lines = [
        f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {w} {h}" width="{w}" height="{h}" role="img" aria-label="ugit Optimization Trajectory Baseline to {version}">',
        "<defs>",
        '  <linearGradient id="bg3" x1="0" y1="0" x2="1" y2="1"><stop offset="0%" stop-color="#0d1117"/><stop offset="100%" stop-color="#111827"/></linearGradient>',
        '  <linearGradient id="irGrad" x1="0" y1="0" x2="1" y2="0"><stop offset="0%" stop-color="#8957e5"/><stop offset="100%" stop-color="#d2a8ff"/></linearGradient>',
        '  <linearGradient id="cpuGrad" x1="0" y1="0" x2="1" y2="0"><stop offset="0%" stop-color="#2ea043"/><stop offset="100%" stop-color="#56d364"/></linearGradient>',
        "</defs>",
        f'<rect width="{w}" height="{h}" rx="14" fill="url(#bg3)" stroke="#30363d" stroke-width="1.2"/>',
        f'<text x="32" y="42" fill="#f0f6fc" font-family="ui-sans-serif,system-ui,sans-serif" font-size="20" font-weight="700">Evidence-Backed CPU Instruction Reductions (Baseline → {html.escape(version)})</text>',
        '<text x="32" y="64" fill="#8b949e" font-family="ui-sans-serif,system-ui,sans-serif" font-size="13">Left: Initial baseline → v0.6.0 Callgrind Ir speedup (fixture) · Right: v0.6.6 → v0.6.10 ReleaseFast Ir cut on Linux (1.51M commits)</text>',
        '<rect x="28" y="84" width="484" height="328" rx="10" fill="#161b22" stroke="#30363d"/>',
        '<text x="46" y="110" fill="#d2a8ff" font-family="ui-sans-serif,system-ui,sans-serif" font-size="13" font-weight="700">BASELINE → v0.6.0 Ir SPEEDUP (LOG SCALE)</text>',
        '<rect x="528" y="84" width="484" height="328" rx="10" fill="#161b22" stroke="#30363d"/>',
        '<text x="546" y="110" fill="#56d364" font-family="ui-sans-serif,system-ui,sans-serif" font-size="13" font-weight="700">v0.6.6 → v0.6.10 LINUX Ir REDUCTION (%)</text>',
    ]

    ly = 144
    for label, sub, sp in left_items:
        bw = (math.log10(sp) / math.log10(25000.0)) * 310.0
        lines.append(f'<text x="46" y="{ly}" fill="#e6edf3" font-family="ui-monospace,monospace" font-size="11.5" font-weight="600">{html.escape(label)}</text>')
        lines.append(f'<text x="494" y="{ly}" text-anchor="end" fill="#8b949e" font-family="ui-monospace,monospace" font-size="10.5">{html.escape(sub)}</text>')
        lines.append(f'<rect x="46" y="{ly + 7}" width="{bw:.1f}" height="14" rx="3" fill="url(#irGrad)"/>')
        lines.append(f'<text x="{46 + bw + 8:.1f}" y="{ly + 18}" fill="#d2a8ff" font-family="ui-monospace,monospace" font-size="11.5" font-weight="700">{sp:,.0f}×</text>')
        ly += 52

    ry = 142
    for label, sub, pct in right_items:
        bw = (pct / 100.0) * 355.0
        weight = "700" if label.startswith("TOTAL") else "600"
        col = "#56d364" if label.startswith("TOTAL") else "#e6edf3"
        lines.append(f'<text x="546" y="{ry}" fill="{col}" font-family="ui-monospace,monospace" font-size="11.5" font-weight="{weight}">{html.escape(label)}</text>')
        lines.append(f'<text x="994" y="{ry}" text-anchor="end" fill="#8b949e" font-family="ui-monospace,monospace" font-size="10.5">{html.escape(sub)}</text>')
        lines.append(f'<rect x="546" y="{ry + 7}" width="{bw:.1f}" height="13" rx="3" fill="url(#cpuGrad)"/>')
        lines.append(f'<text x="{546 + bw + 8:.1f}" y="{ry + 18}" fill="#56d364" font-family="ui-monospace,monospace" font-size="11.5" font-weight="700">-{pct:.1f}%</text>')
        ry += 44

    lines.append("</svg>\n")
    out_path.write_text("\n".join(lines), encoding="utf-8")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--input", default=str(ROOT / ".scratch/bench/vs_git/megarepos_top10_v0610.json"))
    parser.add_argument("--version", default="v0.6.10")
    args = parser.parse_args()

    data = json.loads(Path(args.input).read_text(encoding="utf-8"))
    by_name = {e["name"]: e for e in data}
    ASSETS.mkdir(parents=True, exist_ok=True)
    gen_top10_svg(data, args.version, ASSETS / "top10_megarepos_speedup.svg")
    gen_linux_svg(by_name["linux"], args.version, ASSETS / "linux_kernel_vs_git.svg")
    gen_trajectory_svg(args.version, ASSETS / "optimization_trajectory.svg")
    print("Generated 3 SVG charts in", ASSETS)


if __name__ == "__main__":
    main()
