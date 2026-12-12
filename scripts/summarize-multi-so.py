#!/usr/bin/env python3
"""Summarize multi-.so benchmark JSON results."""
import glob
import json
import os
import re

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT_DIR = os.path.join(HERE, "results-multi-so")

rows = {}
for path in sorted(glob.glob(os.path.join(OUT_DIR, "*.json"))):
    with open(path, encoding="utf-8") as fh:
        data = json.load(fh)
    match = re.search(r"_([a-z0-9]+)\.json$", os.path.basename(path))
    if not match:
        continue
    label = match.group(1)
    hist = data["DurationHistogram"]
    p = {x["Percentile"]: x["Value"] * 1000 for x in hist["Percentiles"]}
    rows[label] = (data["ActualQPS"], hist["Avg"] * 1000, p[50], p[99], p[99.9])

if not rows:
    raise SystemExit("No results found. Run scripts/bench-multi-so.sh first.")

bare = rows["bare"][0]
order = ["bare", "splitmin", "merged10", "split10", "mergedlarge", "splitlarge"]
print("label\tQPS\trel_bare\tavg_ms\tp50_ms\tp99_ms\tp99.9_ms")
for k in order:
    if k not in rows:
        continue
    qps, avg, p50, p99, p999 = rows[k]
    print(f"{k}\t{qps:.0f}\t{100*qps/bare:.1f}%\t{avg:.3f}\t{p50:.3f}\t{p99:.3f}\t{p999:.3f}")

print("\nsplit vs merged (same plugin count):")
for merged, split in [("merged10", "split10"), ("mergedlarge", "splitlarge")]:
    if merged in rows and split in rows:
        qm, qs = rows[merged][0], rows[split][0]
        print(f"  {merged} {qm:.0f} vs {split} {qs:.0f}: split {100*(qs/qm-1):+.1f}% QPS, "
              f"avg RT {rows[split][1]-rows[merged][1]:+.3f}ms")
