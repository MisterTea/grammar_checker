#!/usr/bin/env python3
"""Prints per-file line coverage.

  coverage_report.py jacoco REPORT.xml [REPORT.xml ...]
      Android: merges JaCoCo reports (unit and instrumented) line by line.
  coverage_report.py xcresult RESULT.xcresult [TARGET ...]
      macOS and iOS: an Xcode result bundle's coverage, optionally only
      for the named targets.
"""

import json
import subprocess
import sys
import xml.etree.ElementTree as ET


def print_table(rows):
    """rows: (name, covered, total), printed with a total line."""
    width = max([len(name) for name, _, _ in rows] + [5])
    covered_sum = total_sum = 0
    for name, covered, total in sorted(rows):
        covered_sum += covered
        total_sum += total
        percent = 100.0 * covered / total if total else 100.0
        print(f"{name:<{width}}  {percent:5.1f}%  {covered:>5}/{total}")
    percent = 100.0 * covered_sum / total_sum if total_sum else 100.0
    print(f"{'TOTAL':<{width}}  {percent:5.1f}%  {covered_sum:>5}/{total_sum}")


def jacoco(paths):
    lines = {}
    for path in paths:
        root = ET.parse(path).getroot()
        for package in root.iter("package"):
            for source in package.iter("sourcefile"):
                name = f"{package.get('name')}/{source.get('name')}"
                covered = lines.setdefault(name, {})
                for line in source.iter("line"):
                    number = int(line.get("nr"))
                    hit = int(line.get("ci")) > 0
                    covered[number] = covered.get(number, False) or hit
    print_table([
        (name.split("/")[-1], sum(covered.values()), len(covered))
        for name, covered in lines.items() if covered
    ])


def xcresult(path, targets):
    report = json.loads(subprocess.check_output(
        ["xcrun", "xccov", "view", "--report", "--json", path]))
    rows = []
    for target in report["targets"]:
        if targets and not any(target["name"].startswith(t) for t in targets):
            continue
        for source in target["files"]:
            rows.append((f"{target['name'].split('.')[0]}/{source['name']}",
                         source["coveredLines"], source["executableLines"]))
    print_table(rows)


def main():
    if len(sys.argv) < 3 or sys.argv[1] not in ("jacoco", "xcresult"):
        sys.exit(__doc__)
    if sys.argv[1] == "jacoco":
        jacoco(sys.argv[2:])
    else:
        xcresult(sys.argv[2], sys.argv[3:])


if __name__ == "__main__":
    main()
