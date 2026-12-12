#!/usr/bin/env python3
"""Revert proofs for the money-sender guard.

Each proof reverts exactly one fix in `lib/src/core/money.dart`, runs the test that
is supposed to catch it, restores the file byte-for-byte, and prints the real
flutter output. A proof whose test still passes is printed as a FAILURE, because a
test that cannot fail is worse than no test.

Run: python3 tool/prove_money_guard.py
"""
import hashlib
import re
import subprocess
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
MONEY = REPO / "lib/src/core/money.dart"
STORE = REPO / "lib/src/data/store.dart"
FLUTTER = "/home/ubuntu/flutter/bin/flutter"

# (name, target_file, old_text, new_text, test_file, test_name)
PROOFS = [
    (
        MONEY,
        "sender guard: a personal number is not money",
        """  // Who said it, before what it says. A body is prose; the sender is identity.
  // Without this a keyboard smash from a friend became a ₹199.7 crore debit.
  if (sender != null && !moneySenderAllows(sender, body)) return null;
""",
        "",
        "test/sender_guard_test.dart",
        "every spelling of a mobile is a person",
    ),
    (
        MONEY,
        "currency guard: two currencies is a refusal",
        """  // Two currencies in one line and no pipe joining them: the rupee figure is a
  // guess, so there is no defensible amount to record.
  if (isAmbiguousCurrency(body)) return null;
""",
        "",
        "test/sender_guard_test.dart",
        "the junk line is refused by the sender rule and, alone, by currency",
    ),
    (
        MONEY,
        "ceiling: a nine-figure amount is dropped",
        """  // An amount above [kMaxTransactionAmount] is not a retail movement, so the
  // parse is wrong somewhere and the row is dropped whole. Keeping it and hoping
  // the UI hides it is not an option: the hero sums every row it is given.
  if (amount > kMaxTransactionAmount) return null;
""",
        "",
        "test/sender_guard_test.dart",
        "a nine-figure debit is dropped whole, not stored and hidden",
    ),
    (
        MONEY,
        "promotional header is not money",
        """  if (_moneyCategoryLetter(raw) == 'P') return false;
""",
        "",
        "test/sender_guard_test.dart",
        "a promotional header cannot be money even from a known bank",
    ),
    (
        MONEY,
        "receipt reference counts as structure",
        r"""  RegExp(r'\b(?:order|consumer)\s*(?:id|no\.?|number)\s*[:#]?\s*[a-z0-9][a-z0-9\-]{3,}',
      caseSensitive: false),
""",
        "",
        "test/sender_guard_test.dart",
        "a printed receipt for a bill is enough structure, on its own",
    ),
    (
        MONEY,
        "the pipe form of a converted amount is not ambiguous",
        """  if (RegExp(r'\\|\\s*(?:₹|(?:RS|INR|Rs)\\.?\\s*)').hasMatch(body)) return false;
""",
        "",
        "test/sender_guard_test.dart",
        "a bank alert that writes the foreign figure against the rupee one is fine",
    ),
    (
        STORE,
        "ingest forwards the sender to the parser",
        """            nowMs: record.receivedAt,
            sender: record.sender,
""",
        """            nowMs: record.receivedAt,
""",
        "test/money_guard_store_test.dart",
        "a single-currency person message is refused too, which needs the sender",
    ),
]


def run(cmd):
    return subprocess.run(cmd, cwd=REPO, shell=True, capture_output=True, text=True)


def main():
    original = MONEY.read_bytes()
    digest = hashlib.sha256(original).hexdigest()
    store_digest = hashlib.sha256(STORE.read_bytes()).hexdigest()
    failures = 0
    try:
        for target, name, old, new, test_file, test_name in PROOFS:
            base = target.read_bytes()
            text = base.decode()
            if old not in text:
                print(f"SKIP  {name}: the fix is not in money.dart as written", flush=True)
                failures += 1
                continue
            reverted = text.replace(old, new, 1)
            if reverted == text:
                print(f"SKIP  {name}: revert changed nothing", flush=True)
                failures += 1
                continue
            target.write_text(reverted)
            r = run(
                f"{FLUTTER} test {test_file} --plain-name "
                f"{shell_quote(test_name)} 2>&1 | tail -6"
            )
            target.write_bytes(base)
            red = ("Some tests failed" in r.stdout) or ("[E]" in r.stdout) or (
                r.returncode != 0
            )
            print(f"{'RED  ' if red else 'FAIL '} {name}", flush=True)
            print("      test:", test_name, flush=True)
            for line in r.stdout.strip().splitlines():
                print("      " + line, flush=True)
            print(flush=True)
            if not red:
                failures += 1
    finally:
        MONEY.write_bytes(original)
        now = hashlib.sha256(MONEY.read_bytes()).hexdigest()
        print("restored money.dart:", "identical" if now == digest else "DIFFERS!", flush=True)
        store_now = hashlib.sha256(STORE.read_bytes()).hexdigest()
        print("restored store.dart:", "identical" if store_now == store_digest else "DIFFERS!", flush=True)
    print("PROOFS:", "all red as required" if failures == 0 else f"{failures} NOT red", flush=True)
    return 0 if failures == 0 else 1


def shell_quote(value):
    return "'" + value.replace("'", "'\\''") + "'"


if __name__ == "__main__":
    sys.exit(main())
