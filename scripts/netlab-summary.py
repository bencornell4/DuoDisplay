#!/usr/bin/env python3
"""Summarises repeated `DuoDisplay --netlab --json` runs: per scenario and mode, the median
(and range) of the key numbers over all files given.

    scripts/netlab-summary.py bench/final-rep*.jsonl
"""
import json
import statistics
import sys
from collections import defaultdict

KEYS = [("shown", "shown", "{:.0f}"), ("p50", "p50 ms", "{:.1f}"), ("p95", "p95 ms", "{:.1f}"),
        ("p99", "p99 ms", "{:.0f}"), ("freezes", "freezes", "{:.0f}"), ("frozenMs", "frozen ms", "{:.0f}"),
        ("lostFrames", "lost", "{:.0f}"), ("keyframes", "keyfr.", "{:.0f}"), ("sentMbps", "Mbit/s", "{:.1f}"),
        ("psnr", "PSNR", "{:.1f}"), ("cpuPercent", "CPU %", "{:.0f}")]

runs = defaultdict(list)
order = []
for path in sys.argv[1:]:
    for line in open(path):
        line = line.strip()
        if not line or line == "{}":
            continue
        r = json.loads(line)
        k = (r["scenario"], r["mode"])
        if k not in runs:
            order.append(k)
        runs[k].append(r)


def cell(values, fmt):
    values = [v for v in values if v is not None and v >= 0]
    if not values:
        return "–"
    med = statistics.median(values)
    s = fmt.format(med)
    if len(values) > 1 and max(values) != min(values):
        s += " (" + fmt.format(min(values)) + "–" + fmt.format(max(values)) + ")"
    return s


print("| scenario | mode | n | " + " | ".join(k[1] for k in KEYS) + " |")
print("|" + "---|" * (3 + len(KEYS)))
for k in order:
    rs = runs[k]
    print(f"| {k[0]} | {k[1]} | {len(rs)} | " + " | ".join(cell([r.get(key) for r in rs], fmt) for key, _, fmt in KEYS) + " |")
