#!/usr/bin/env python3
"""Prove the v11 migration test by reverting each backfill statement alone."""
import json
import re
import shutil
import subprocess
from pathlib import Path

ROOT = Path("/home/ubuntu/projects/smsgrid-app")
STORE = ROOT / "lib/src/data/store.dart"
TEST = "test/store_test.dart"
NAME = "gains the payment"

REVERTS = [
    (
        "the v11 backfill no longer copies the balance onto the movement",
        """    await db.execute('''
      UPDATE card_payments
         SET balance = (
               SELECT tp.balance FROM transactions tp
                WHERE tp.message_id = card_payments.message_id
                  AND tp.balance IS NOT NULL
                ORDER BY tp.id LIMIT 1),
             balance_account = (
               SELECT tp.account FROM transactions tp
                WHERE tp.message_id = card_payments.message_id
                  AND tp.balance IS NOT NULL
                ORDER BY tp.id LIMIT 1)
       WHERE balance IS NULL AND message_id IS NOT NULL
    ''');""",
        "",
    ),
    (
        "the v11 backfill leaves cash_at null (falls back to nothing)",
        """         SET cash_at = COALESCE(
               (SELECT tp.occurred_at FROM transactions tp
                 WHERE tp.message_id = card_payments.message_id
                 ORDER BY tp.id LIMIT 1),
               paid_at)""",
        """         SET cash_at = paid_at + 99""",
    ),
    (
        "the v11 backfill names no owning message for the cash",
        """    await db.execute('''
      UPDATE card_payments
         SET cash_message_id = message_id
       WHERE cash_message_id IS NULL
    ''');""",
        "",
    ),
]


def run():
    p = subprocess.run(
        ["flutter", "test", TEST, "--plain-name", NAME],
        cwd=ROOT,
        capture_output=True,
        text=True,
        env={**__import__("os").environ, "TZ": "UTC", "PATH": "/home/ubuntu/flutter/bin:" + __import__("os").environ["PATH"]},
    )
    out = p.stdout + p.stderr
    # The LAST progress line is the result: `00:00 +12 -3: Some tests failed.`
    # Reading the first match returns the `+0` the run started with, which is how a
    # harness can report 0 passed for a green run.
    pairs = re.findall(r"\+(\d+)(?: -(\d+))?", out)
    passed = int(pairs[-1][0]) if pairs else 0
    failed = int(pairs[-1][1] or 0) if pairs else 0
    return p.returncode, passed, failed, out


def main():
    original = STORE.read_text()
    results = []
    try:
        rc, ps, fl, _ = run()
        results.append({"revert": "baseline (no revert)", "exit": rc, "passed": ps, "failed": fl})
        print(f"baseline: rc={rc} passed={ps} failed={fl}")
        for name, old, new in REVERTS:
            if old not in original:
                results.append({"revert": name, "error": "anchor not found"})
                print(f"ANCHOR MISSING: {name}")
                continue
            STORE.write_text(original.replace(old, new, 1))
            rc, ps, fl, out = run()
            results.append({"revert": name, "exit": rc, "passed": ps, "failed": fl})
            print(f"{'RED ' if fl or rc else 'GREEN'} rc={rc} passed={ps} failed={fl} :: {name}")
            STORE.write_text(original)
    finally:
        STORE.write_text(original)
        (ROOT / "tool/w11_migration_revert_results.json").write_text(json.dumps(results, indent=1))
    bad = [r for r in results if "error" in r]
    # A revert "went red" if the file's tests failed OR the run exited non-zero for
    # any reason. Counting only `failed` misses an assertion at load time.
    reverts = [r for r in results if "baseline" not in r["revert"] and "error" not in r]
    red = [r for r in reverts if r["failed"] > 0 or r["exit"] != 0]
    green = [r for r in reverts if r not in red]
    print(f"\n{len(reverts)} reverts run, {len(red)} red, {len(green)} still green, {len(bad)} broken anchors")
    for r in green:
        print(f"  STILL GREEN: {r['revert']}")


main()
