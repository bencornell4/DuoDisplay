"""Summarizes DuoDisplay "Senden:" stats lines (from `log show --style compact`) on stdin.

Usage: python3 -I scripts/wifi-sweep-summary.py <warmup lines> name1 name2 ...
The log is split at each "Retune requested" line; segment i gets name i.
"""
import re
import statistics as st
import sys

warm = int(sys.argv[1])
names = sys.argv[2:]
segments, cur = [], None
for line in sys.stdin.read().splitlines():
    if "Retune requested" in line:
        cur = []
        segments.append(cur)
    elif cur is not None:
        cur.append(line)


def num(pattern, line):
    m = re.search(pattern, line)
    return float(m.group(1)) if m else None


def mean(v):
    return st.mean(v) if v else float("nan")


print(f"{'config':20s} {'fps':>5s} {'Mbit/s':>6s} {'target':>6s} {'encMs':>6s} {'latMs':>6s} {'p95':>6s} {'max':>6s} {'lost':>5s} {'<30fps s':>8s}")
for name, seg in zip(names, segments):
    start = [l.split("Stream starting: ", 1)[1] for l in seg if "Stream starting" in l]
    s = [l for l in seg if "Senden:" in l][warm:]
    fps = [num(r"(\d+) fps", l) for l in s]
    mb = [num(r"([\d.]+) Mbit/s", l) for l in s]
    tgt = [x for x in (num(r"target ([\d.]+)", l) for l in s) if x is not None]
    enc = [num(r"Encoder ([\d.]+) ms", l) for l in s]
    lat = sorted(x for x in (num(r"capture→frame ([\d.]+)", l) for l in s) if x is not None)
    lmax = [x for x in (num(r"\(max ([\d.]+)\)", l) for l in s) if x is not None]
    lost = sum(num(r"(\d+) lost", l) or 0 for l in s)
    slow = sum(1 for f in fps if f < 30)
    p95 = lat[max(0, int(len(lat) * 0.95) - 1)] if lat else float("nan")
    print(f"{name:20s} {mean(fps):5.1f} {mean(mb):6.1f} {mean(tgt):6.1f} {mean(enc):6.1f} {mean(lat):6.1f} {p95:6.1f} "
          f"{max(lmax, default=float('nan')):6.1f} {lost:5.0f} {slow:8d}")
    if start:
        print("    " + start[-1][:150])
