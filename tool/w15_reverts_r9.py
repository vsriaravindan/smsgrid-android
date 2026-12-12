#!/usr/bin/env python3
"""Round nine: prove each fix red on revert.

Three anchors in `lib/src/data/store.dart`, each reverted in a copy of the tree. A fix with
no red test is a fix with no proof, and the three tests that must stay green are the
controls (a real second payment, a hand-recorded payment, and the same-statement fold).

  RV26 `cycle_key` back into the reader's twin test  -> the cross-statement duplicate returns
  RV27 the window clamps back to 31 days             -> the one-statement and quarterly splits
  RV28 the shortest gap instead of the modal one     -> a revised due date narrows the window

RV26 alone is the reader/fold disagreement. RV27 alone is the dishonest clamp. RV28 alone is
the QA-named "a revised due date is not a shorter cycle" family.
"""
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = "/home/ubuntu/projects/smsgrid-app"
STORE = "lib/src/data/store.dart"
TESTS = ["test/card_fold_identity_rule_test.dart", "test/card_fold_straddle_test.dart"]

HONEST_WINDOW = """String _kCardPeriodMs(String card) => 'MIN($_kDefaultCardPeriodMs, '
    'MAX($_kMinCardPeriodMs, COALESCE(('
    'SELECT g.gap FROM ('
    '  SELECT b.due_at - (SELECT MAX(b2.due_at) FROM card_bills b2'
    '                      WHERE b2.card_id = b.card_id AND b2.due_at < b.due_at) AS gap'
    '    FROM card_bills b'
    '   WHERE b.card_id = $card AND b.due_at IS NOT NULL'
    ') g'
    ' WHERE g.gap >= $_kMinCardPeriodMs'
    ' GROUP BY g.gap'
    ' ORDER BY COUNT(*) DESC, g.gap DESC'
    ' LIMIT 1), $_kDefaultCardPeriodMs)))';"""

# Round eight's function: start at 31 days, only ever lower it, clamp 1..62.
SHORTEST_31 = """String _kCardPeriodMs(String card) => 'MIN(5356800000, MAX(86400000, COALESCE(('
    'SELECT MIN(g.gap) FROM ('
    '  SELECT b.due_at - (SELECT MAX(b2.due_at) FROM card_bills b2'
    '                      WHERE b2.card_id = b.card_id AND b2.due_at < b.due_at) AS gap'
    '    FROM card_bills b'
    '   WHERE b.card_id = $card AND b.due_at IS NOT NULL'
    ') g'
    ' WHERE g.gap >= 86400000), 2678400000)))';"""

# The honest expression, but crushed to a month: the dead 62-day ceiling.
CRUSHED_31 = HONEST_WINDOW.replace(
    "'MIN($_kDefaultCardPeriodMs, '", "'MIN(2678400000, '"
).replace("), $_kDefaultCardPeriodMs)))'", "), 2678400000)))'")

REVERTS = [
    (
        "RV26 cycle_key back in the reader's twin test",
        [
            (
                "    '                 WHERE __twin.card_id = $alias.card_id'\n"
                "    '                   AND __twin.id <> $alias.id'",
                "    '                 WHERE __twin.card_id = $alias.card_id'\n"
                "    '                   AND __twin.cycle_key = $alias.cycle_key'\n"
                "    '                   AND __twin.id <> $alias.id'",
            ),
        ],
    ),
    (
        "RV27 the window is clamped back to 31 days",
        [(HONEST_WINDOW, CRUSHED_31)],
    ),
    (
        "RV28 the shortest statement gap instead of the modal one",
        [(HONEST_WINDOW, SHORTEST_31)],
    ),
]


def bare(line_name):
    """The test's name without the file path either source may have prefixed."""
    return line_name.partition(".dart: ")[2].strip() if ".dart: " in line_name \
        else line_name.strip()


def red_names(out):
    """Failed test names, unioned from the progress lines and the summary tail.

    The summary truncates with "... and N more", and a progress line can be overwritten by
    the next test, so neither source is complete on its own. The authoritative *count* is the
    reporter's own `-M` counter, read by [failure_count]; this returns names for the record.
    """
    seen = []
    for line in out.splitlines():
        m = re.match(r"^\d\d:\d\d \+\d+ -\d+: (.*?) \[E\]$", line)
        if m:
            name = bare(m.group(1))
            if not name.startswith("loading ") and name not in seen:
                seen.append(name)
    if "Failing tests:" in out:
        for line in out.split("Failing tests:", 1)[1].splitlines():
            line = line.strip()
            if ".dart: " not in line:
                continue
            name = bare(line)
            if name and name not in seen:
                seen.append(name)
    return seen


def failure_count(out):
    """The reporter's own failure counter: the `-M` in its last progress line."""
    count = 0
    for line in out.splitlines():
        m = re.match(r"^\d\d:\d\d \+\d+ -(\d+):", line)
        if m:
            count = int(m.group(1))
    return count


def run(label, edits):
    work = tempfile.mkdtemp(prefix="rv26_")
    try:
        shutil.copytree(
            ROOT,
            work,
            dirs_exist_ok=True,
            ignore=shutil.ignore_patterns("build", ".git", "android", "linux", "dist"),
        )
        path = f"{work}/{STORE}"
        src = open(path).read()
        for anchor, replacement in edits:
            if anchor not in src:
                print(f"{label}: ANCHOR MISSING — the revert proves nothing")
                return None
            src = src.replace(anchor, replacement, 1)
        open(path, "w").write(src)

        env = dict(__import__("os").environ)
        env["PATH"] = "/home/ubuntu/flutter/bin:" + env.get("PATH", "")
        env["TZ"] = "UTC"
        proc = subprocess.run(
            ["/home/ubuntu/flutter/bin/flutter", "test", *TESTS],
            cwd=work,
            capture_output=True,
            text=True,
            env=env,
            timeout=1200,
        )
        out = proc.stdout + proc.stderr
        names = red_names(out)
        counted = failure_count(out)
        print(f"\n=== {label} ===")
        print(f"exit {proc.returncode}  red: {counted}  (named {len(names)})")
        for name in names:
            print("  -", name)
        if "Error: " in out and not names:
            print("COMPILE ERROR:", out[:800])
        return counted, names
    finally:
        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    only = sys.argv[1] if len(sys.argv) > 1 else None
    total = 0
    for label, edits in REVERTS:
        if only and only not in label:
            continue
        counted, names = run(label, edits)
        total += counted
    print(f"\nred on revert: {total}")
