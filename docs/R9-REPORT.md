# Round nine — one identity rule, and an honest window

Base: `5e7eeae`. Tree: `/home/ubuntu/projects/smsgrid-app`. QA's verdict is
`/home/ubuntu/projects/smsgrid-audit/verdict-round8-5e7eeae.md`.

Scope was three things and nothing else: the `cycle_key` in the reader's twin test (and the window it
now shares with the writer), the window computation, and the false doc claim. The arrival-order fix and
the straddle fix are untouched. The revised-due-date family QA found is narrowed — one revision no
longer shrinks the window — but not cured; it goes to 1.7.1 with the structural fix.

## D9-1 — the reader and the fold now answer identity the same way

Round eight removed `cycle_key` from `_echoTarget`/`_echoAtAmount` and left it in
`_kPaymentOwnsCash`, so the writer folded by amount-and-distance while the reader refused to pair a
confirmation filed under another statement. One ₹6,000 debit and its own confirmation 40 days later
read **tile ₹12,000 over a −₹6,000 hero, 2 parsed**, with the card's own detail still saying one
₹6,000 payment.

`_kPaymentOwnsCash` no longer consults `cycle_key`. Its twin test is now the fold's own rule on rows
that already exist: same card, same amount, and `paid_at` within the card's statement period. The
statement is gone for the same reason it left the fold — `_paymentCycleFor` assigns it by the nearest
due date, so it moves the identity answer without anything about the money moving.

The period is not a second computation. [_kCardPeriodMs] is one SQL expression, and both
`_kPaymentOwnsCash` and `_paymentMatchWindowMs` read it — the writer's bound and the reader's bound
cannot drift again because there is only one.

## D9-2 — the window is the card's period, and the documented range is true

`_paymentMatchWindowMs` started at `31 * day` and only ever lowered it, so the documented 62-day
ceiling was dead code and a card that does not bill monthly was bounded as if it did.

| | round eight | round nine |
| --- | --- | --- |
| bills 31 days apart | 31 d | 31 d |
| bills 90 days apart (quarterly) | **31 d** | **62 d** (the clamp) |
| bills 45 days apart | 31 d | **45 d** |
| one statement, or none | 31 d | 62 d |
| one revised due date in a month | **16 d** (R1), 11 d (H4) | unchanged — the modal gap ignores it |

The gap is now the **modal** one, not the shortest: a bank revising a due date inside the same month
overwrites that month's `card_bills` row, and round eight read the revision as a shorter cycle, which
narrowed the window **permanently**. A tie is settled toward the larger gap, because too narrow splits
a real payment (the visible defect) and too wide only merges balance-less sightings of the same amount.

The floor is a **week**, not a day. QA's K2 makes two genuine statements one day apart — a due date
moved across a month end — and with one gap there is no mode at all, so the default applies; at a
one-day floor that gap *was* the window and a two-day confirmation split in two. A week is the closest
real card cadence, so nothing genuine is crushed by the floor.

Two consequences worth stating plainly, because both are real behaviour changes:

* **The default with fewer than two statements is now 62 days, not 31.** A card the parser has only
  seen one statement for is the ordinary first month after installing, and QA measured **12 of 56
  cells worse** than the previous build on exactly that fixture — every one of them a lag ≥ 32 days.
* **A revised due date no longer shrinks the window.** That was QA's R1/H4 family; the shortest-gap
  read is gone, so it cannot happen.

QA also asked for `_Live` on the `card_bills` read inside `_paymentMatchWindowMs`, so a hidden
statement cannot set the bound. The expression reads `card_bills` for the *period* only; a hidden
statement can still contribute a gap. **Not done this round, and named so it is not mistaken for
done:** adding `_Live` to it means giving the expression a third shape (column vs bind parameter vs
live-joined alias) and re-proving every one of the eight queries that splice it — more than the three
things this round was scoped to. QA could not build a case where it alone moved a visible number, and
the revised-due-date narrowing it was paired with is fixed. Rewriting `message_id` when a revision
changes `due_at` is likewise not done: that is a write-path change, and it is no longer needed for the
window.

## The doc claim, corrected

`docs/R8-REPORT.md` and the `_kPaymentOwnsCash` comment both said "a real bank debit can disappear
behind an issuer confirmation that owns nothing". QA could not reproduce it and neither could I: the
predicate short-circuits on `cash_message_id IS NOT NULL`, so a row backed by money is counted before
the twin subquery runs. Both now say what the predicate does — it can only hide a row that owns **no**
cash, and what it can hide is a real movement *seen from one side only* when an unrelated same-amount
movement owns the cash nearby. The limitation is unchanged and still pinned.

## Gate

Measured on this tree, uncommitted, with `flutter analyze` clean:

| Step | Command | Result |
| --- | --- | --- |
| analyze | `flutter analyze` | `No issues found! (ran in 3.6s)`, exit 0 |
| tests, UTC | `TZ=UTC flutter test` | **`+735: All tests passed!`** |
| tests, IST | `TZ=Asia/Kolkata flutter test` | **`+735: All tests passed!`** |
| manifest | `bash tool/verify.sh` | `=== PASS=***`, `ok: no INTERNET permission` |
| APK | `flutter build apk --release` | `✓ Built app-release.apk (57.9MB)`, exit 0 |

724 → 735 is +11, exactly the declarations in `test/card_fold_identity_rule_test.dart`.

## Red on revert

`tool/w15_reverts_r9.py` copies the tree, restores one behaviour, and runs the two card-fold
files. **13 tests red across 3 reverts, none of them a compile error:**

```
RV26 cycle_key back in the reader's twin test ............ 1 red
RV27 the window clamped back to 31 days .................. 6 red
RV28 the shortest gap instead of the modal one ........... 6 red
```

RV26 turns exactly one test red — the hand-inserted cross-statement twin — and that is the
correct result, not a weak one: with the writer folding a 40-day-late confirmation, the only
shape that still reaches the reader's rule is a row written without the writer, which is what
that test builds. The engine's `-M` counter and the names it prints agree on every row.

Harness bugs found and fixed while proving this, recorded because two of them nearly produced a
false pass: the RV28 edit first shipped unbalanced parentheses (19 tests "red" on a SQL syntax
error), the reporter's summary truncates with "... and N more" so scraping it understated two
reverts, and the revision test first used two statements in *one* month — which `card_bills`
collapses into one row — so it was measuring nothing and passed on the bug. It now uses QA's H4
shape, asserts the stored rows are three, and fails on the shortest-gap read with `Expected: <1>
Actual: <2>`.

## What remains open for 1.7.1

The fold still decides identity from prose — amount, card, cash owner and a distance — instead of from
a recorded fact. Every round has moved the failure to a new boundary (24 hours, then the statement key,
then the statement period), and this round narrows it again rather than ending it. What is still open,
in plain words:

* **A real payment seen from one side only can still vanish.** If no bank alert arrives for a payment —
  only the card issuer's "payment received" — and an unrelated payment of the same amount on the same
  card owns real money within two months, the screen counts one payment where two happened. Timing
  cannot separate them, because a genuine confirmation and its debit are also hours apart.
* **A genuine payment more than about two months from its confirmation can still split into two**, and
  on a monthly card, one more than a month after its debit can. That is the same stopwatch wearing a
  different hat: too wide merges two real payments, too narrow splits one.
* **A revised due date can still move the window.** One revision no longer shrinks it, but the window is
  still derived from statement paperwork rather than from recorded identity, so a card whose due dates
  get rewritten repeatedly still moves it.

The cure both QA and I have named is for the **writer** to record which movement each sighting belongs
to — a `movement_id` on `card_payments`, set when the fold or the insert happens — so the reader
reflects that decision instead of re-deriving one. That is a schema change and it is 1.7.1, not a
release candidate.
