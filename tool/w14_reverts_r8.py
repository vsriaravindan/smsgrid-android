#!/usr/bin/env python3
"""Round eight: prove each fix red on revert.

Anchors are exact strings in `lib/src/data/store.dart`; each is replaced with a
counterpart in a copy of the tree, `flutter test` runs against that copy, and the
`[E]` names are collected. A fix with no red test is a fix with no proof.
"""
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = "/home/ubuntu/projects/smsgrid-app"
STORE = "lib/src/data/store.dart"

# (name, anchor, replacement, test files to run)
# Each revert is a list of (anchor, replacement) edits, because removing a parameter
# from a helper is not a one-line anchor: the signature and the call site move together.
REVERTS = [
    (
        "RV23 the straddle splits again (cycle_key back in the echo test)",
        [
            (
                """  static Map<String, Object?>? _echoTarget(
    List<Map<String, Object?>> candidates, {
    required int paidAt,
    required int windowMs,
  }) {
    for (final Map<String, Object?> row in candidates) {
      if (row['cash_message_id'] == null && row['message_id'] != null) continue;
      if ((paidAt - (row['paid_at']! as num).toInt()).abs() > windowMs) continue;
      return row;
    }
    return null;
  }""",
                """  static Map<String, Object?>? _echoTarget(
    List<Map<String, Object?>> candidates, {
    required String cycle,
    required Set<String> billedCycles,
  }) {
    for (final Map<String, Object?> row in candidates) {
      if (row['cash_message_id'] == null && row['message_id'] != null) continue;
      final String rowCycle = '${row['cycle_key']}';
      if (billedCycles.contains(rowCycle) && rowCycle != cycle) continue;
      return row;
    }
    return null;
  }""",
            ),
            (
                """        final Map<String, Object?>? target = _echoTarget(
          candidates,
          paidAt: paidAt,
          windowMs: await _paymentMatchWindowMs(db, cardId: cardId),
        );""",
                """        final Map<String, Object?>? target = _echoTarget(
          candidates,
          cycle: cycle,
          billedCycles: await _billedCycles(db, cardId: cardId),
        );""",
            ),
            (
                """  /// How far apart two sightings of one card payment may be and still be one movement.""",
                """  static Future<Set<String>> _billedCycles(
    sql.DatabaseExecutor db, {
    required int cardId,
  }) async {
    final List<Map<String, Object?>> rows = await db.rawQuery(
      'SELECT DISTINCT cycle_key FROM card_bills WHERE card_id = ?',
      <Object?>[cardId],
    );
    return <String>{
      for (final Map<String, Object?> row in rows) '${row['cycle_key']}',
    };
  }

  /// How far apart two sightings of one card payment may be and still be one movement.""",
            ),
        ],
        ["test/card_fold_straddle_test.dart", "test/card_fold_identity_test.dart"],
    ),
    (
        "RV24 the upper bound is removed (an echo folds at any distance)",
        [
            (
                """      final int windowMs = await _paymentMatchWindowMs(db, cardId: cardId);
      Map<String, Object?>? waiting;
      for (final Map<String, Object?> row in candidates) {
        if ((paidAt - (row['paid_at']! as num).toInt()).abs() > windowMs) continue;
        waiting = row;
        break;
      }
      if (waiting != null) {""",
                """      final int windowMs = await _paymentMatchWindowMs(db, cardId: cardId);
      Map<String, Object?>? waiting;
      for (final Map<String, Object?> row in candidates) {
        waiting = row;
        break;
      }
      if (waiting != null) {""",
            ),
        ],
        ["test/card_fold_straddle_test.dart"],
    ),
    (
        "RV25 cardPaymentsFor loses the ownership guard",
        [
            (
                """      'WHERE p.card_id = ? AND p.cycle_key = ? AND ${_Live.childIsLive('p')} '
      '  AND ${_kPaymentOwnsCash('p')} '
      'ORDER BY p.paid_at DESC',""",
                """      'WHERE p.card_id = ? AND p.cycle_key = ? AND ${_Live.childIsLive('p')} '
      'ORDER BY p.paid_at DESC',""",
            ),
        ],
        ["test/card_fold_straddle_test.dart"],
    ),
]

FLUTTER = "/home/ubuntu/flutter/bin/flutter"


def red_names(out):
    names = []
    for line in out.splitlines():
        m = re.search(r"\[E\]\s*$", line)
        if m:
            # The progress line reads "<time> +N -M: <group> <name> [E]"
            head = line.split(": ", 1)[-1]
            names.append(head.replace(" [E]", "").strip())
    return names


def failing_list(out):
    if "Failing tests:" not in out:
        return []
    tail = out.split("Failing tests:", 1)[1]
    return [ln.strip().lstrip("/").split(".dart: ")[-1] for ln in tail.splitlines() if ".dart:" in ln]


def main():
    results = []
    for name, edits, files in REVERTS:
        tmp = tempfile.mkdtemp(prefix="rv8_")
        work = os.path.join(tmp, "app")
        # A copy big enough to run tests, without the 1.8G build directory.
        shutil.copytree(
            ROOT, work,
            ignore=shutil.ignore_patterns("build", ".dart_tool", ".git", "android", "linux"),
        )
        shutil.copytree(os.path.join(ROOT, ".dart_tool"), os.path.join(work, ".dart_tool"))
        path = os.path.join(work, STORE)
        src = open(path).read()
        missing = [a for a, _ in edits if a not in src]
        if missing:
            print(f"ANCHOR MISSING: {name} ({len(missing)} of {len(edits)})")
            results.append({"revert": name, "error": f"anchor missing x{len(missing)}"})
            shutil.rmtree(tmp, ignore_errors=True)
            continue
        for anchor, replacement in edits:
            src = src.replace(anchor, replacement, 1)
        open(path, "w").write(src)
        env = dict(os.environ)
        env["TZ"] = "UTC"
        env["PATH"] = "/home/ubuntu/flutter/bin:" + env.get("PATH", "")
        proc = subprocess.run(
            [FLUTTER, "test"] + files,
            cwd=work, capture_output=True, text=True, env=env, timeout=900,
        )
        out = proc.stdout + proc.stderr
        reds = red_names(out)
        listed = failing_list(out)
        print(f"\n=== {name}")
        print(f"    exit={proc.returncode} red_lines={len(reds)} listed={len(listed)}")
        for r in listed:
            print(f"    - {r}")
        results.append(
            {
                "revert": name,
                "exit": proc.returncode,
                "red": len(reds),
                "listed": listed,
                "tail": out.strip().splitlines()[-1] if out.strip() else "",
            }
        )
        shutil.rmtree(tmp, ignore_errors=True)
    open("/home/ubuntu/projects/smsgrid-audit/evidence-r8/reverts-r8.json", "w").write(
        json.dumps(results, indent=2)
    )
    total = sum(len(r.get("listed", [])) for r in results)
    print(f"\n{len(results)} anchors, {total} red names")


if __name__ == "__main__":
    os.makedirs("/home/ubuntu/projects/smsgrid-audit/evidence-r8", exist_ok=True)
    main()
