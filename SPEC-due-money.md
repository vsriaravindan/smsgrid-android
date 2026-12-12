# SMSGrid — three fixes from the Due screen

From the owner, with a screenshot of the Due tab:

1. *"When i touch the bill payment or the travel it should show more detailed of what it is but its
   doing nothing"*
2. *"i want all overdues to be hidden in separate tab and only current dues or reminders be visible
   in front"*
3. *"i want to just bring cc as a separate column (like before) no changes with algo or anything
   just bring it to a new column"*

Repo: `/home/ubuntu/projects/smsgrid-app`, master, clean, at 1.8.0.

---

## 1. Tapping a reminder does nothing (a real defect)

Measured: `reminders` has `message_id INTEGER NOT NULL` and the card at
`lib/src/ui/reminders_screen.dart` (~line 293) builds a `Glass` with **no `onTap` at all**. The
only ways to touch a card are Done, Snooze and the overflow menu. So a reminder for a ₹5,223 bill
shows a title and nothing else — the owner cannot see the message it came from.

A person tapping "Bill payment — ₹5,223" wants the SMS. Build that:

- The whole card is tappable, opening the message detail for `message_id`.
- If the message was deleted or hidden, say so in one line rather than opening a blank screen.
- The row shows enough to know what it is before tapping: for a bill, the **bill amount and the
  due date**; for travel, the **ticket/PNR if the body carried one, plus the date**. Read what is
  actually stored; do not invent a field that is not there.
- If a reminder has no `message_id` (a reminder the owner added by hand), the tap opens a small
  detail sheet with what is known — title, amount, due date — and no dead button.

## 2. Overdue gets its own tab

Today every group is drawn in one list: overdue at the top, then this week, later, older, settled.
The owner wants the **front to be only what is current**, with overdue hidden behind its own tab.

Build two tabs on the Due screen:

- **Current** — today, this week, later. Anything still ahead of you, or due today.
- **Overdue** — the `DueGroup.overdue` rows, with a count badge.

Rules that keep it honest:

- The header count keeps telling the truth: "12 active · 2 overdue" stays accurate regardless of
  which tab is open.
- Opening the app lands on **Current**. Overdue is not hidden, it is one tap away and its count is
  visible from the front tab.
- The existing Bills/Parcels switch still works. These are tabs *within* the bills list, not a
  replacement for it — check how the screen currently lays out its tabs before adding a row of
  them, and keep it to one tab strip, not two stacked.
- Done and Snooze keep working in both tabs, and marking a reminder done moves it out of both.
- The grace window behaviour does not change: an ignored reminder still demotes to `older` after
  `kDueOverdueGraceMs`, and `older`/`settled` stay behind the history toggle.

## 3. Credit-card payments get their own column on the Money screen

Currently the Money page draws: Accounts, Cards, Daily spend, Where it went, Top merchants,
Movements — with card bill payments folded into "Paid to cards" inside the net-cash-flow card.

The owner wants **credit cards as their own column** again, as it was before.

**No algorithm change.** Every number stays exactly as it is computed today; this is a layout
change only. That is explicit in the owner's words: *"no changes with algo or anything just bring
it to a new column"*.

- On a wide layout, credit cards get their own column alongside the money column, rather than being
  a section buried under the cash-flow card. On a phone width, stack them — the column is a
  responsive intention, not a reason to squeeze text.
- The existing Cards section content (issuer, tail, amount due, days to due) moves into it
  unchanged. Do not reformat the figures, do not re-derive them.
- Whatever the Money screen shows today for card payments must still be reachable. If card payments
  move out of the hero card into the column, the hero's arithmetic must not change.
- Nothing about the fold, the ownership rule or the money guards is touched. **If a total changes
  by one paisa, the change is wrong.**

## Proof

- A widget test that tapping a reminder's card opens the message detail, and that a reminder with
  no message id opens the detail sheet instead of nothing.
- A widget test that the Current tab excludes overdue rows, the Overdue tab contains them, and the
  header counts are the same from both.
- A test that the card column renders the same figures the Cards section rendered before — read
  the values, not just that a widget exists.
- `flutter analyze` clean; `flutter test` green under UTC and Asia/Kolkata; state the count.
- Screenshots: Due (both tabs) and Money (with the column). Render them, **look at them**, and say
  what you see.

## Not in scope

No change to the money fold, the card identity rules, the classifier, the ranker or the guards.
No version bump and no release build — I do that after verification.
