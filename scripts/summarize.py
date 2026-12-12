#!/usr/bin/env python3
"""Summarize Fortio JSON results produced by scripts/bench.sh."""
import glob
import json
import os
import re

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
files = sorted(glob.glob(os.path.join(HERE, "results", "*.json")))

rows = []
for path in files:
    with open(path, encoding="utf-8") as fh:
        data = json.load(fh)
    match = re.search(r"_n(\d+)\.json$", os.path.basename(path))
    if not match:
        continue
    n = int(match.group(1))
    hist = data["DurationHistogram"]
    p = {x["Percentile"]: x["Value"] * 1000 for x in hist["Percentiles"]}
    rows.append((n, data["ActualQPS"], hist["Avg"] * 1000,
                 p[50], p[90], p[99], p[99.9]))

rows.sort()
if not rows:
    raise SystemExit("No results JSON found. Run scripts/bench.sh first.")

base = rows[0][1]
print("n\tQPS\trel\tavg_ms\tp50_ms\tp90_ms\tp99_ms\tp99.9_ms")
for n, qps, avg, p50, p90, p99, p999 in rows:
    print(f"{n}\t{qps:.0f}\t{100*qps/base:.1f}%\t{avg:.3f}\t"
          f"{p50:.3f}\t{p90:.3f}\t{p99:.3f}\t{p999:.3f}")
