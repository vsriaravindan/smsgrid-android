# Round eight — Defect A, C, B

Base: `72674f3`. Tree: `/home/ubuntu/projects/smsgrid-app`. Nothing else was touched: the
arrival-order fix, P7 and the numberless-debit family are as they were.

## Verdict

| Defect | State | Proof |
| --- | --- | --- |
| **A** — a straddle across a statement midpoint books twice | **Fixed** | 3 tests + 1 control; all red on `72674f3`, green now |
| **C** — `cardPaymentsFor` has no cash-ownership guard | **Fixed** | 2 query tests + 1 rendered-screen test, red on `72674f3` |
| **B** — the twin test decides by amount, hiding a real payment | **Pinned, not fixed** | 2 tests stating today's behaviour; needs a schema change |

A's fix is the **smaller** of the two you offered, not the rewrite: the fold keeps its shape and
stops consulting `cycle_key`. I did not need to stop and ask, because it turned out not to be a
rewrite of `recordCardPayment`.

## Defect A — the statement no longer decides identity

`_echoTarget` and `_echoAtAmount` asked three questions and one of them was
`billedCycles.contains(rowCycle) && rowCycle != cycle`. `_paymentCycleFor` assigns a cycle by the
**nearest due date**, so a debit at 23:50 and its confirmation at 00:10 are filed under different
bills and that clause refused the fold. Twenty minutes split one payment into two rows, a ₹12,000
tile under a −₹6,000 hero, and a due ₹6,000 low.

Both helpers now ask: same card, same amount, **one candidate owns cash**, and the two instants
are within the card's own billing period (`_paymentMatchWindowMs`). The statement is not consulted
at all — which bill a payment paid is attribution, and attribution is now free to be wrong without
splitting a movement.

The bound replaces the missing upper bound as well (your A2):

* measured from the card's own `card_bills.due_at` — the modal gap between statements;
* clamped to a week–62 days, defaulting to 62 days when the card has no usable gap.

> **Superseded in round nine.** The shortest gap is wrong (one revised due date is not a shorter
> billing cycle) and a start of 31 days made the 62-day ceiling dead code. Round nine reads the
> **modal** gap instead, clamps a week to 62 days honestly, and defaults to 62 when the card has
> no usable gap (fewer than two statements, or only gaps under a week). See "Round nine" at the
> foot of this file and `test/card_fold_identity_rule_test.dart`.

So a card with no statements at all is bounded too. Ninety-day-apart sightings are two payments
(two rows, ₹12,000 tile, −₹12,000 hero), which is the repo's stated principle that losing a real
payment is the worse error.

**Fold first, assign the cycle after** turned out to be unnecessary. The fold updates an existing
row in place and never rewrites `cycle_key`, so a confirmation filed under the far bill folds onto
the debit's row and the debit's cycle stands. That is why this is the small fix: only the evidence
test changed, not the order of operations. Folding first would have needed a re-assignment pass,
and that would have been the rewrite you asked me to stop for.

## Defect C — one query, and the third time this shape has appeared

`cardPaymentsFor` now carries `${_kPaymentOwnsCash('p')}`, the same predicate as every other
reader. Evidence on screen, not in a query:

*pre-fix* — `OUTSTANDING ₹10,000` … `REPAYMENTS 2 recorded, each counted once` (`Card credit
₹10,000`, `Bank debit ₹10,000`) … `Dec 2026 · settled`
*fixed* — `OUTSTANDING ₹10,000` … `REPAYMENTS 1 recorded` (`Bank debit ₹10,000`) … `Dec 2026 ·
₹10,000 paid`

Screenshots: `smsgrid-audit/evidence-r8/r8-card-detail-prefix.png` and `-fixed.png`. Both read
with vision, not just rendered.

**Every `card_payments` read in the tree, and whether it carries the ownership test:**

| Site | Line | Guard |
| --- | --- | --- |
| `ledgerSummary` — the "Paid to cards" tile | :2209 | yes |
| `ledgerSummary` — the movements caption | :2228 | yes |
| `cardCycles` — a cycle's `paid` | :3298 | yes |
| `cardCycles` — the "has any payment" existence test | :3305 | yes |
| `cardPaymentsFor` — the card detail list | :3337 | **added this round** |
| `movementTotals('card_payment')` — the drill-down header | :3549 | yes |
| `_cardPaymentMovements` — the Movements list | :3677 | yes |
| `recordCardPayment` — the fold's own candidate read | :2614 | n/a: this is the writer's input |
| `_applyV8`, `_movePayments`, `_backfillPaymentEvidence` | migrations | n/a: write paths |
| `_deleteEmptyCards`, `_cardEvidence`, backup export | existence / copy | n/a: no figure is shown |

That is the whole table. There is one payment reader left without the guard and it is the fold
itself, which must see every row — including the duplicates — to decide what they are.

## Defect B — pinned, and it is worse than an amount collision

Your call was "fix it if the fix is contained, otherwise pin it". It is **not** contained, and
A's fix does not make it fall out: F1's two payments are two hours apart, so no window separates
them (a genuine confirmation and its debit are also hours apart), and "who owns the cash" is
exactly the fact in dispute.

The predicate can only ever hide a row that owns **no** cash. Its first two clauses settle that:
`message_id IS NULL` (recorded by hand, owns its cash by construction) and
`cash_message_id IS NOT NULL` (a bank debit already owns it) are both counted before the twin
subquery runs, and QA could not build a shape in which a row backed by money is dropped. The real,
narrower direction is **a movement seen from one side only**: an issuer's confirmation with no bank
alert behind it, or an alert that printed no balance, hidden because an unrelated movement of the
same amount owns the cash nearby. F1 is that shape — ₹5,000 paid where ₹10,000 left the account.
An earlier draft of this report claimed the opposite ("a real bank debit can disappear behind an
issuer confirmation that owns nothing"); that sentence was wrong and is corrected here.

Pinned by two tests (`... an amount twin is not an identity (known limitation)`), recorded in
`docs/HANDOFF.md`. The next round's fix is: `card_payments` grows a `movement_id`, the writer sets
it when it folds or records, and `_kPaymentOwnsCash` becomes a read of that column instead of a
re-derivation.

## Gate

| Step | Command | Result |
| --- | --- | --- |
| analyze | `flutter analyze` | `No issues found! (ran in 1.6s)`, exit 0 |
| tests, UTC | `TZ=UTC flutter test` | **`+724: All tests passed!`** |
| tests, IST | `TZ=Asia/Kolkata flutter test` | **`+724: All tests passed!`** |
| manifest | `bash tool/verify.sh` | `=== PASS=***`, `ok: no INTERNET permission` |
| APK | `flutter build apk --release` | `✓ Built app-release.apk (57.9MB)`, exit 0 |

713 → 724 is +11, exactly the declarations in the new file (`card_fold_straddle_test.dart`).

## Red on revert

`tool/prove_prefix_r8.py` restores `72674f3`'s `store.dart` into a copy of this tree — nothing else
changed — and runs the new file. **7 of 11 red**, and the 4 that pass are the controls:

```
- A debit ten minutes before the midpoint, confirmation ten after: one row
- A the same straddle with the confirmation 60 hours late: still one row
- A the straddle with a debit that prints no balance is one row too
- A a confirmation two statements later is not adopted by a debit
- C cardPaymentsFor returns only rows that own cash
- C the card detail cannot say OUTSTANDING above a row marked settled
- C the detail screen never draws OUTSTANDING above a settled row
red: 7 of 11
```

`tool/w14_reverts_r8.py` reverts one behaviour at a time on the current tree (3 anchors, 6 distinct
tests red):

| Revert | Tests red |
| --- | --- |
| RV23 `cycle_key` back in the echo test (+ `_billedCycles` restored) | 3 — both straddles and the balance-less one |
| RV24 the upper bound removed | 1 — the two-statements-later case |
| RV25 `cardPaymentsFor` loses the guard | 2 — both C tests |

## A fixture bug worth recording

The first version of these tests passed on `72674f3`. The parser stores a due date at local
noon, so under `UTC` the midpoint was 24 Jan **12:00** and my "straddle" straddled nothing. The
tests now read `card_bills.due_at` back out of the database instead of constructing the instant,
and the pre-fix run is red in **both** `TZ=UTC` and `TZ=Asia/Kolkata`.

## Verified / not verified

Verified: everything in the gate table, by running it on this tree; the two screenshots by reading
them; the pre-fix failures by running the same test file against the shipped `store.dart`.

Not verified: anything on a phone. There is no device or emulator on this machine, so the taps, the
SMS provider reads and the alarms remain unproven — as before.
