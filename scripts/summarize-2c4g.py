#!/usr/bin/env python3
"""Summarize 2c4g benchmark JSON results (passthrough vs basic-auth)."""
import glob
import json
import os
import re

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT_DIR = os.path.join(HERE, "results-2c4g")

rows = []
for path in sorted(glob.glob(os.path.join(OUT_DIR, "*.json"))):
    with open(path, encoding="utf-8") as fh:
        data = json.load(fh)
    match = re.search(r"_(pt|ba)_n(\d+)\.json$", os.path.basename(path))
    if not match:
        continue
    mode, n = match.group(1), int(match.group(2))
    hist = data["DurationHistogram"]
    p = {x["Percentile"]: x["Value"] * 1000 for x in hist["Percentiles"]}
    rows.append((mode, n, data["ActualQPS"], hist["Avg"] * 1000,
                 p[50], p[99], p[99.9]))

rows.sort(key=lambda r: (r[0], r[1]))
if not rows:
    raise SystemExit("No results found. Run scripts/bench-2c4g.sh first.")

bare = [r for r in rows if r[0] == "pt" and r[1] == 0][0][2]
print("mode\tn\tQPS\trel_bare\tavg_ms\tp50_ms\tp99_ms\tp99.9_ms")
for mode, n, qps, avg, p50, p99, p999 in rows:
    print(f"{mode}\t{n}\t{qps:.0f}\t{100*qps/bare:.1f}%\t{avg:.3f}\t"
          f"{p50:.3f}\t{p99:.3f}\t{p999:.3f}")
