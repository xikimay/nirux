"""Summarize synthetic timings and the coverage map's execution counts."""

import json
import math
import os
from pathlib import Path
import sys


def timings(log, baseline, commit):
    previous = json.loads(baseline.read_text()) if baseline.exists() else {}
    rows = {}
    for line in log.splitlines():
        if line.startswith("NIRUX_PERF|"):
            _, name, median, p95 = line.split("|")
            median, p95 = float(median), float(p95)
            if name in rows or not (0 < median <= p95 and math.isfinite(p95)):
                raise ValueError(f"Invalid measurement for {name}")
            rows[name] = [median, p95]

    for group in ("History", "Files", "Memory", "Checkpoint", "CI log", "Usage", "iPhone"):
        if not any(name.startswith(group + " · ") for name in rows):
            raise ValueError(f"Missing measurements for {group}")

    print("## Release timings on synthetic data\n")
    if previous:
        print(f"Compared with {previous['commit'][:10]} on the same CPU model, macOS and Swift version.\n")
    print("Review median increases of at least 20% and 0.5 ms. Confirm with another run before drawing conclusions.\n")
    print("| Workload | Median (ms) | p95 (ms) | Change in median |")
    print("| --- | ---: | ---: | ---: |")
    for name in sorted(rows, key=lambda key: rows[key][0], reverse=True):
        median, p95 = rows[name]
        old = previous.get("times", {}).get(name)
        change = "—"
        if old:
            change = f"{median / old[0] - 1:+.1%}"
            if median >= 1.2 * old[0] and median - old[0] >= 0.5:
                change = f"**Review {change}**"
        print(f"| {name} | {median:.3f} | {p95:.3f} | {change} |")
    baseline.write_text(json.dumps({"commit": commit, "times": rows}) + "\n")


def coverage(directory, source):
    # Keep one line per file, measured within a single test class.
    peaks = {}
    for path in directory.iterdir():
        for row in path.read_text().splitlines():
            hits, line, test, file = row.split(maxsplit=3)
            if not file.endswith(".swift") or file.startswith("/"):
                continue
            peaks[file] = max(peaks.get(file, (0,)), (int(hits), line, test))
    print("## Where to profile next\n")
    print("Highest line count per Swift file in one test class. Counts measure repetition. Time the operation before optimizing it.\n")
    print("| Hits | Source | Test class |")
    print("| ---: | --- | --- |")
    for file in sorted(peaks, key=lambda key: peaks[key], reverse=True)[:15]:
        hits, line, test = peaks[file]
        print(f"| {hits:,} | [{file}:{line}](<{source}/{file}#L{line}>) | {test} |")


if __name__ == "__main__":
    action, path = sys.argv[1:]
    commit = os.environ["GITHUB_SHA"]
    if action == "--counts":
        coverage(Path(path), f"https://github.com/{os.environ['GITHUB_REPOSITORY']}/blob/{commit}")
    else:
        timings(Path(action).read_text(), Path(path), commit)
