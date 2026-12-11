#!/usr/bin/env python3
"""Prove movement_totals_test by reverting the aggregate it pins."""
import json
import os
import re
import subprocess
from pathlib import Path

ROOT = Path("/home/ubuntu/projects/smsgrid-app")
STORE = ROOT / "lib/src/data/store.dart"
TEST = "test/movement_totals_test.dart"

REVERTS = [
    (
        "the aggregate drops the live-message test (a hidden row still counts)",
        """    final String where = conditions.isEmpty
        ? 'WHERE m.deleted = 0 AND m.blocked = 0'
        : 'WHERE ${conditions.join(' AND ')} AND m.deleted = 0 AND m.blocked = 0';
    final List<Map<String, Object?>> rows = await _db.rawQuery(
      'SELECT COUNT(*) AS n, COALESCE(SUM(t.amount), 0) AS total'
      '  FROM transactions t JOIN messages m ON m.id = t.message_id'
      ' $where',""",
        """    final String where = conditions.isEmpty
        ? 'WHERE 1 = 1'
        : 'WHERE ${conditions.join(' AND ')}';
    final List<Map<String, Object?>> rows = await _db.rawQuery(
      'SELECT COUNT(*) AS n, COALESCE(SUM(t.amount), 0) AS total'
      '  FROM transactions t JOIN messages m ON m.id = t.message_id'
      ' $where',""",
    ),
    (
        "the aggregate ignores the merchant filter (every merchant reads as one)",
        """    if (merchant != null) {
      conditions.add("COALESCE(t.merchant, 'Unknown') = ?");
      args.add(merchant);
    }
    final String where = conditions.isEmpty""",
        """    final String where = conditions.isEmpty""",
    ),
]


def run():
    p = subprocess.run(
        ["flutter", "test", TEST],
        cwd=ROOT,
        capture_output=True,
        text=True,
        env={**os.environ, "TZ": "UTC",
             "PATH": "/home/ubuntu/flutter/bin:" + os.environ["PATH"]},
    )
    out = p.stdout + p.stderr
    pairs = re.findall(r"\+(\d+)(?: -(\d+))?", out)
    passed = int(pairs[-1][0]) if pairs else 0
    failed = int(pairs[-1][1] or 0) if pairs else 0
    return p.returncode, passed, failed


def main():
    original = STORE.read_text()
    results = []
    try:
        rc, ps, fl = run()
        results.append({"revert": "baseline (no revert)", "exit": rc,
                        "passed": ps, "failed": fl})
        print(f"baseline: rc={rc} passed={ps} failed={fl}")
        for name, old, new in REVERTS:
            if old not in original:
                results.append({"revert": name, "error": "anchor not found"})
                print(f"ANCHOR MISSING: {name}")
                continue
            STORE.write_text(original.replace(old, new, 1))
            rc, ps, fl = run()
            results.append({"revert": name, "exit": rc, "passed": ps, "failed": fl})
            verdict = "RED  " if (fl or rc) else "GREEN"
            print(f"{verdict} rc={rc} passed={ps} failed={fl} :: {name}")
            STORE.write_text(original)
    finally:
        STORE.write_text(original)
        (ROOT / "tool/w9_filtered_totals_revert_results.json").write_text(
            json.dumps(results, indent=1))
    bad = [r for r in results if "error" in r]
    reverts = [r for r in results
               if "baseline" not in r["revert"] and "error" not in r]
    red = [r for r in reverts if r["failed"] > 0 or r["exit"] != 0]
    green = [r for r in reverts if r not in red]
    print(f"\n{len(reverts)} reverts run, {len(red)} red, {len(green)} still green, "
          f"{len(bad)} broken anchors")


main()
