# SMSGrid 1.8.0

Built from your own phone. Backend work by Architect, verified against your decoded backup of
3,265 messages.

## What changed

**Asking to be your SMS app now happens on its own.** Before this, the only way to become the
default SMS app was a button buried in Settings — so a fresh install sat there receiving nothing
while Android handed every message to whatever app already had the role. Now the app asks on
launch, the same way every other SMS app does. Ask once per launch, never in a loop, never after
you say no until you open it again. Decline and it still works read-only.

**Your conversations collapse to one per real sender.** Measured on your messages: **678 threads
before, 377 after**, with no message left orphaned and no duplicate keys. Your slice bank alone was
23 separate conversations (`AD-SLCBNK-T`, `VM-SLCBNK-S`, `JX-SLCBNK-T` …) because of the telecom
operator's routing prefix; it is now 2 — one for alerts, one for service. Tapping a personal number
shows everything from that number, however it was spelled (`+91…`, `91…`, `…`).

Marketing deliberately stays apart: a `-P` sender is never merged into a bank's alert thread, so a
cashback offer can't bury a payment notification.

**A personal number can no longer invent money.** This one is a real defect, from a message in your
own inbox:

```
sghkkbcrty $300000, -₹1,997,000,000 spent from your account
```

A keyboard smash from a phone number, with a rupee figure typed as a joke. It was being read as a
**₹199.7 crore debit**, which made your Money total meaningless. There are now three guards: a
personal number is never a money sender, a message carrying two currencies with no bank-style `|`
is refused, and an amount above ₹10 crore — a hundred times the largest genuine movement in your
corpus, ₹1,14,995 — is dropped whole rather than clipped.

Measured on your full backup: **1,405 transactions before, 1,329 after.** The 76 removed are the
junk line, 70 promotional messages (`-P` marketing: cashback, loan offers, a mattress discount), and
6 rows that name no account, balance or reference. Every bank in the table still produces its
transaction at its stated amount, and one gas receipt (₹963, Indane) was kept by widening the rule.

**Savings accounts show the bank and the last four digits** — `Kotak ••1547`, not `XX1547`. The bank
comes from the sender, not a guess from the message body. Your eight accounts resolve as: slice
(1547, 0098), IndusInd (3202), Equitas (7435), Kotak (7683, 1590), ICICI (5005, 2000).

**Bank fraud warnings no longer land in spam.** 98 bank messages were misfiled, including
*"Wrong MPIN entered for Kotak811 App login"* — a security alert you would never have seen.
Bank rules were anchored on a sender shape that real headers never match; they now match.

**Codes rank first when they matter.** Your sort setting was `newest`, so the smart ordering never
actually ran. It is now the default for a fresh install, and a message with an unused, unexpired
code is promoted — including codes inside messages the classifier filed as spam, which previously
produced no code row at all and could never be promoted.

## Install

`smsgrid-1.8.0-universal.apk` — one file, all three architectures, installs on any Android phone.
It upgrades in place; the package name is unchanged and the database migrates to schema 12 on first
launch, rewriting your existing 3,265 messages into the new conversation keys.

**The first launch will ask to be your SMS app.** Accept it and Android starts sending new messages
here instead of SMS Organizer.

## What was verified, and what was not

Verified on the build machine: `flutter analyze` clean, **822 tests** passing under both UTC and
India time, 13 fixes each proven by reverting it and watching the test go red, and a full replay of
your 3,265-message backup through the real database for each before/after number above.

The release APK was audited with `aapt2` (version 1.8.0, code 18, no INTERNET permission — nothing
leaves the phone) and `apksigner` (v1, v2 and v3 all valid, signed with your upload key).

**Not verified: nothing has run on a phone.** There is no device and no emulator on this machine.
The launch prompt, the new conversation grouping and the bank labels are proven by tests and by
replaying your data, not by watching them on a screen. If the role prompt does not appear, the
Settings card still offers the manual route and records which outcome Android gave.

## Known

- A bank or brand not in the table is only treated as a money sender when its message carries a
  structural marker (a masked account tail, a balance, a limit, a reference). One insurance
  "payment successful" message (₹871) is dropped as a result. Say if you want that loosened.
- Two cards from the same issuer sharing an amount can still book one payment twice.
