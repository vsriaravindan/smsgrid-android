#!/usr/bin/env python3
"""Prove each fix in W9 by reverting it alone and watching card_fold_order_test fail.

A regression test nobody has seen fail is a test nobody can defend. This reverts one
change at a time, runs the test file alone, and records how many tests went red — the
number that goes in the report, not the green count.
"""

import json
import re
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path("/home/ubuntu/projects/smsgrid-app")
STORE = ROOT / "lib/src/data/store.dart"
DETAIL = ROOT / "lib/src/ui/money_detail_screen.dart"
TESTS = ["test/card_fold_order_test.dart", "test/card_payment_list_test.dart"]

# (name, file, old, new)
REVERTS = [
    (
        "the fold reads the candidate message's balance, not the row's stored one",
        STORE,
        "       COALESCE(p.balance, t.balance) AS printed_balance,",
        "       t.balance AS printed_balance,",
    ),
    (
        "the fold forgets a balance it was told (the confirmation erases the debit)",
        STORE,
        """    if (balance != null) {
      // The row's own number is what decides every later message at this amount, so
      // the first balance ever printed for the movement is the one the row keeps. A
      // confirmation never has one, which is why the row, not the message, has to
      // carry it.
      values['balance'] = balance;
      if (balanceAccount != null) values['balance_account'] = balanceAccount;
    }""",
        """    if (balance != null && balance > 1e15) {
      values['balance'] = balance;
    }""",
    ),
    (
        "the tile windows paid_at again (defect 2)",
        STORE,
        "                          AND p.cash_at >= COALESCE(?, 0)), 0) AS card_payments,",
        "                          AND p.paid_at >= COALESCE(?, 0)), 0) AS card_payments,",
    ),
    (
        "the cash instant stays at the confirmation's time (defect 2)",
        STORE,
        """      <String, Object?>{
        'cash_message_id': messageId,
        // The bank's own instant. Before this, the row carried the confirmation's
        // time, and a movement confirmed at 08:00 and debited at 14:00 sat outside a
        // window the hero counted it inside.
        'cash_at': cashAt,
      },""",
        """      <String, Object?>{
        'cash_message_id': messageId,
      },""",
    ),
    (
        "the list header sums the rendered rows again (defect 3)",
        DETAIL,
        "    final ({int count, double total})? totals = _totals;",
        "    final ({int count, double total})? totals = null;",
    ),
    (
        "a folded sighting keeps its cash flag too (one payment counts twice)",
        STORE,
        """    if (owner != null && owner != messageId) {
      // The money is already counted on the first account-side sighting. This one is
      // the same movement said again, so it must not count a second time.
      await db.update(
        'transactions',
        <String, Object?>{'cash_flow': 0},
        where: 'message_id = ? AND kind = ?',
        whereArgs: <Object?>[messageId, 'card_payment'],
      );
      return;
    }""",
        """    if (owner != null && owner != messageId) {
      return;
    }""",
    ),
    (
        "the fallback window back to six hours",
        STORE,
        "const int _kPaymentFallbackWindowMs = 24 * 60 * 60 * 1000;",
        "const int _kPaymentFallbackWindowMs = 6 * 60 * 60 * 1000;",
    ),
    (
        "the fold never recognises the other side of a payment (every payment doubles)",
        STORE,
        "    if (foldInto != null) {\n      // A credit of at least the payment's own amount",
        "    if (foldInto != null && false) {\n      // A credit of at least the payment's own amount",
    ),
    (
        "a confirmation no longer folds onto the balance already on the card",
        STORE,
        "      foldInto = sameBalance ?? nearest;",
        "      foldInto = nearest;",
    ),
]


def run_tests() -> tuple[int, int, str]:
    proc = subprocess.run(
        ["flutter", "test", *TESTS],
        cwd=ROOT,
        capture_output=True,
        text=True,
        env={
            **__import__("os").environ,
            "PATH": "/home/ubuntu/flutter/bin:" + __import__("os").environ["PATH"],
        },
        timeout=900,
    )
    out = proc.stdout + proc.stderr
    passed = failed = 0
    # Progress lines look like: `00:05 +7 -1: Some tests failed.`
    for line in out.splitlines():
        # Progress lines look like: `00:05 +7 -1: <test name>`.
        m = re.match(r"^\d\d:\d\d \+(\d+)(?: -(\d+))?", line.strip())
        if not m:
            continue
        passed = max(passed, int(m.group(1)))
        if m.group(2):
            failed = max(failed, int(m.group(2)))
    if "All tests passed" in out and failed == 0:
        pass
    return passed, failed, out


def main() -> int:
    results = []
    passed, failed, _ = run_tests()
    print(f"baseline: {passed} passed, {failed} failed")
    results.append({"revert": "baseline (no revert)", "passed": passed, "failed": failed})

    for name, path, old, new in REVERTS:
        original = path.read_text()
        if old not in original:
            print(f"SKIP {name}: anchor not found")
            results.append({"revert": name, "error": "anchor not found"})
            continue
        try:
            path.write_text(original.replace(old, new, 1))
            p, f, out = run_tests()
            red = [ln.strip() for ln in out.splitlines() if ln.strip().startswith("/home")]
            print(f"{name}: {p} passed, {f} failed")
            for r in red:
                print(f"    red: {r.split(': ', 1)[-1]}")
            results.append({"revert": name, "passed": p, "failed": f, "red": red})
        finally:
            path.write_text(original)

    Path("/home/ubuntu/projects/smsgrid-app/tool/w9_revert_results.json").write_text(
        json.dumps(results, indent=2)
    )
    zero = [r for r in results if r.get("failed") == 0 and "passed" in r and r["revert"] != "baseline (no revert)"]
    print()
    if zero:
        print("UNPROVEN:", [r["revert"] for r in zero])
        return 1
    print("every revert went red")
    return 0


if __name__ == "__main__":
    sys.exit(main())
