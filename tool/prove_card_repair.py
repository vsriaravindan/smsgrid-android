#!/usr/bin/env python3
"""Revert proofs for the numberless-card repair.

Each proof reverts exactly one fix, runs the one test that is supposed to catch it,
restores the file byte-for-byte, and prints the real flutter output. A proof whose
test still passes prints FAIL, because a test that cannot fail is worse than no
test (trap one in AGENTS.md).

The restore-based tests live in `test/card_restore_repair_test.dart` because that is
the path the owner's own backup takes: its `cards` table already holds the
numberless row, so `_applyV13` is what has to resolve it.

Includes the four defects found on the owner's own restore (D4-D7).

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
DEBT = "test/card_debt_test.dart"
D4D7 = "test/card_d4_d7_test.dart"
MONEY = REPO / "lib/src/core/money.dart"

BILL_RUPEE = "\u20b9"

# (target_file, name, old_text, new_text, test_file, test_name)
PROOFS = [
    (
        CARDS,
        "D2: the issuer named before the card word wins over a relayer",
        "  final RegExpMatch? card = RegExp(r'\\bcard\\b').firstMatch(low);\n"
        "  if (card != null) {\n"
        "    final String before = low.substring(0, card.start);\n"
        "    String? best;\n"
        "    int bestAt = -1;\n"
        "    for (final MapEntry<String, String> e in _issuerPatterns.entries) {\n"
        "      for (final RegExpMatch m in RegExp(e.value).allMatches(before)) {\n"
        "        if (m.start > bestAt) {\n"
        "          bestAt = m.start;\n"
        "          best = e.key;\n"
        "        }\n"
        "      }\n"
        "    }\n",
        "  final RegExpMatch? card = null;\n",
        DEBT,
        "an IDFC statement delivered by Kotak is an IDFC statement",
    ),
    (
        STORE,
        "D1: a numberless echo of a stated bill is dropped on restore",
        "      // A numberless row's bill that a named card already states is the same\n"
        "      // statement seen twice. Drop the echo before the residue sweep so a row left\n"
        "      // holding nothing but echoes disappears with it.\n"
        "      await _dropEchoBills(txn);\n\n",
        "",
        DEBT,
        "draws no debt twice and no card without a number",
    ),
    (
        STORE,
        "D3: a row with no number is not drawn as a card",
        "       WHERE COALESCE(c.last4, '') <> ''\n"
        "         AND (b.id IS NOT NULL OR COALESCE(p.paid, 0) > 0\n"
        "              OR EXISTS (\n"
        "                  SELECT 1 FROM card_payments p3\n"
        "                   WHERE p3.card_id = c.id AND ${_Live.childIsLive('p3')}\n"
        "                    AND ${_kPaymentOwnsCash('p3')}\n"
        "                ))\n",
        "       WHERE b.id IS NOT NULL OR COALESCE(p.paid, 0) > 0\n"
        "          OR EXISTS (\n"
        "              SELECT 1 FROM card_payments p3\n"
        "               WHERE p3.card_id = c.id AND ${_Live.childIsLive('p3')}\n"
        "                AND ${_kPaymentOwnsCash('p3')}\n"
        "            )\n",
        DEBT,
        "draws no debt twice and no card without a number",
    ),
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
        "a restore runs the repair, not just the version bump",
    ),

    (
        STORE,
        "a repayment nobody can place is stated, not silently dropped",
        "    final int n = (rows.first['n'] as num?)?.toInt() ?? 0;\n"
        "    if (n == 0) return null;\n"
        "    return (count: n, total: (rows.first['total'] as num?)?.toDouble() ?? 0);\n",
        "    final int n = (rows.first['n'] as num?)?.toInt() ?? 0;\n"
        "    if (n >= 0) return null;\n"
        "    return (count: n, total: (rows.first['total'] as num?)?.toDouble() ?? 0);\n",
        DEBT,
        "draws no debt twice and no card without a number",
    ),
    (
        SCREEN,
        "the screen says the unmatched money in words",
        "  final String amount = moneyMaybe(total, hidden: hidden);\n"
        "  final String noun = count == 1 ? 'repayment' : 'repayments';\n"
        "  return '$count $noun worth $amount could not be matched to a card: the message '\n",
        "  final String amount = moneyMaybe(total, hidden: hidden);\n"
        "  final String noun = count == 1 ? 'repayment' : 'repayments';\n"
        "  return '$count $noun were matched: the message '\n",
        UNIT,
        "a repayment the tiles cannot carry is stated, with its figure",
    ),
    # -------------------------------------------------------------------------
    # D4-D7, found on the same restore and pinned in test/card_d4_d7_test.dart
    # -------------------------------------------------------------------------
    (
        STORE,
        "D4: a stored row's issuer must agree with its own message",
        "      await _reconcileRowIssuers(txn);\n\n",
        "",
        DEBT,
        "draws no debt twice and no card without a number",
    ),
    (
        CARDS,
        "D5: a debit-card spend is never a credit-card repayment",
        "  if (_debitCardRe.hasMatch(low) && !_creditCardRe.hasMatch(low)) return null;\n\n",
        "",
        D4D7,
        "D5: a debit-card purchase is spending, not a repayment the Freecharge debit spend the merchant name mis-filed",
    ),
    (
        MONEY,
        "D5: a debit-card spend moved money out of a bank account",
        "  if (RegExp(r'\\bdebit[\\s-]*card\\b').hasMatch(low)) return true;\n\n",
        "",
        D4D7,
        "D5: a debit-card purchase is spending, not a repayment the stored row is gone and the money is spend, not repayment",
    ),
    (
        CARDS,
        "D6: a payment that failed is not a repayment",
        "  if (_failedPaymentRe.hasMatch(low)) return null;\n\n",
        "",
        D4D7,
        "D6: a failed payment is not a repayment the failure notice the owner was sent",
    ),
    (
        STORE,
        "D7: restore and a fresh ingest agree tile-for-tile",
        "      await _reconcileRowIssuers(txn);\n\n",
        "",
        D4D7,
        "D7: the two paths agree about the owner's corpus every tile matches, not just the total",
    ),
]


def run(cmd):
    return subprocess.run(cmd, cwd=REPO, shell=True, capture_output=True, text=True)


def quote(value):
    return "'" + value.replace("'", "'\\''") + "'"


def main():
    originals = {p: p.read_bytes() for p in {STORE, CARDS, SCREEN, MONEY}}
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
