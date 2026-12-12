#!/usr/bin/env python3
"""Revert proofs for the numberless-card repair.

Each proof reverts exactly one fix, runs the one test that is supposed to catch it,
restores the file byte-for-byte, and prints the real flutter output. A proof whose
test still passes prints FAIL, because a test that cannot fail is worse than no
test (trap one in AGENTS.md).

The restore-based tests live in `test/card_restore_repair_test.dart` because that is
the path the owner's own backup takes: its `cards` table already holds the
numberless row, so `_applyV13` is what has to resolve it.

Run: python3 tool/prove_card_repair.py
"""
import hashlib
import subprocess
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
STORE = REPO / "lib/src/data/store.dart"
CARDS = REPO / "lib/src/core/cards.dart"
SCREEN = REPO / "lib/src/ui/cards_screen.dart"
FLUTTER = "/home/ubuntu/flutter/bin/flutter"

UNIT = "test/card_numberless_test.dart"
RESTORE = "test/card_restore_repair_test.dart"

BILL_RUPEE = "\u20b9"

# (target_file, name, old_text, new_text, test_file, test_name)
PROOFS = [
    (
        CARDS,
        "a bill reminder is not a repayment",
        "  if (extractTransaction(body, nowMs: nowMs) == null &&\n"
        "      _asksForMoneyRe.hasMatch(body)) {\n"
        "    return null;\n"
        "  }\n\n",
        "",
        UNIT,
        "the owner's 5005 reminder parses as nothing at all",
    ),
    (
        STORE,
        "a numberless restatement cannot overwrite a named bill",
        "    if (!namedCard) {\n"
        "      final List<Map<String, Object?>> twin = await db.rawQuery(\'\'\'\n"
        "        SELECT 1 FROM card_bills b JOIN cards c ON c.id = b.card_id\n"
        "         WHERE c.issuer = ? AND COALESCE(c.last4, \'\') <> \'\'\n"
        "           AND b.cycle_key = ? AND ABS(b.due_amount - ?) < 0.005\n"
        "         LIMIT 1\n"
        "      \'\'\', <Object?>[bill.card.issuer, cycle, bill.dueAmount]);\n"
        "      if (twin.isNotEmpty) return false;\n"
        "    }\n\n",
        "",
        UNIT,
        "a numberless restatement cannot overwrite a named bill",
    ),
    (
        STORE,
        "the repair runs on restore, not only on upgrade",
        "    await repairNumberlessCards();\n",
        "",
        RESTORE,
        "a restore reports no negative debt",
    ),
    (
        SCREEN,
        "a negative outstanding is never printed",
        "bool cardIsUnaccounted(Map<String, Object?> row) =>\n"
        "    ((row['unaccounted'] as num?) ?? 0) != 0;\n",
        "bool cardIsUnaccounted(Map<String, Object?> row) => false;\n",
        UNIT,
        'the screen says unattributed instead of "the bank owes me"',
    ),
    (
        SCREEN,
        "the detail page explains instead of printing a figure",
        "String unaccountedExplanation(double due, double paid, {bool hidden = false}) =>\n"
        "    'Statements and repayments for this card arrived without a card number, and '\n"
        "    'they do not add up to one card. ${moneyMaybe(paid, hidden: hidden)} of '\n"
        "    'repayments and ${moneyMaybe(due, hidden: hidden)} of statement are recorded, '\n"
        "    'so no single amount due is shown. Open the statements below to see which card '\n"
        "    'each belongs to.';\n",
        "String unaccountedExplanation(double due, double paid, {bool hidden = false}) =>\n"
        "    moneyMaybe(due - paid, hidden: hidden);\n",
        UNIT,
        "the detail page explains instead of printing a figure",
    ),
    (
        STORE,
        "the query tells a negative debt from a repaid one",
        "               WHEN COALESCE(b.due_amount, 0) - COALESCE(p.paid, 0) < -0.005 THEN 1",
        "               WHEN COALESCE(b.due_amount, 0) - COALESCE(p.paid, 0) < -99999999 THEN 1",
        RESTORE,
        "the query flags impossible debt",
    ),
]


def run(cmd):
    return subprocess.run(cmd, cwd=REPO, shell=True, capture_output=True, text=True)


def quote(value):
    return "'" + value.replace("'", "'\\''") + "'"


def main():
    originals = {p: p.read_bytes() for p in {STORE, CARDS, SCREEN}}
    digests = {p: hashlib.sha256(b).hexdigest() for p, b in originals.items()}
    failures = 0
    try:
        for target, name, old, new, test_file, test_name in PROOFS:
            base = originals[target]
            text = base.decode()
            if old not in text:
                print("SKIP  %s: the fix is not in %s as written" % (name, target.name), flush=True)
                failures += 1
                continue
            target.write_text(text.replace(old, new, 1))
            r = run("%s test %s --plain-name %s 2>&1 | tail -6"
                    % (FLUTTER, test_file, quote(test_name)))
            target.write_bytes(base)
            red = "Some tests failed" in r.stdout or "[E]" in r.stdout or r.returncode != 0
            print(("RED   " if red else "FAIL  ") + name, flush=True)
            print("      test: " + test_name, flush=True)
            for line in r.stdout.strip().splitlines():
                print("      " + line, flush=True)
            print(flush=True)
            if not red:
                failures += 1
    finally:
        for path, blob in originals.items():
            path.write_bytes(blob)
            ok = hashlib.sha256(path.read_bytes()).hexdigest() == digests[path]
            print("restored %s: %s" % (path.name, "identical" if ok else "DIFFERS!"), flush=True)
    print("PROOFS: " + ("all red as required" if failures == 0 else "%d NOT red" % failures),
          flush=True)
    return 0 if failures == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
