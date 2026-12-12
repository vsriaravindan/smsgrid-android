# SMSGrid 1.7.0

The Money page now adds up. The caption, the net cash flow, "Paid to cards", the Movements list
and each card's amount due are computed one way, so they can no longer disagree about a single
payment.

## What changed

**A credit-card payment is one movement, however far apart its two messages arrive.** Your bank's
debit and the issuer's confirmation are two sightings of one payment. The app used to connect them
only within 24 hours, then only within one statement. A Friday debit confirmed on Monday became two
payments: ₹6,000 left your account, "Paid to cards" read ₹12,000, and the card said ₹8,000 due on a
₹20,000 bill you had already paid ₹6,000 of. It now matches on amount, card and the card's own
billing period, and ignores which statement each message was filed under.

**A row that moved no money is not counted as paid.** A confirmation is a sighting of a payment,
not a payment. It no longer reaches the tile, the Movements list or the card's paid total unless it
is the only sighting the app ever received — in which case it still settles the bill.

**The Movements list shows one row per movement.** It used to have one row per SMS, so a payment
seen from both sides was drawn twice: two −₹6,000 rows under a hero of −₹6,000.

**Two accounts printing the same balance are two payments.** A ₹6,000 debit from XX4321 leaving
₹44,000 and a ₹6,000 debit from XX9999 also leaving ₹44,000 used to fold into one, halving your
spending.

**The upgrade to schema 11 repairs old rows.** A payment recorded by 1.6.x from the issuer's
confirmation pointed at a message with no balance, so the upgrade lost the next real payment at that
amount. The migration now reads the movement's best evidence and keeps its balance.

**Drill-down totals match the tile above them.** A ₹200 refund used to make Food read ₹700 across
two entries above a ₹500 tile. Tiles, lists and headers now share one filter.

## Install

Download `smsgrid-1.7.0-universal.apk` below and open it on the phone. One file, all three
architectures inside, so it installs on any Android phone. It upgrades your existing SMSGrid in
place — the package name is unchanged and the database migrates on first launch.

Allow "install unknown apps" for your file manager if it asks.

## What was verified, and what was not

Verified on the build machine: 735 tests pass under both UTC and India time, `flutter analyze` is
clean, the release APK's manifest was audited (no INTERNET permission — nothing leaves the phone),
and `apksigner` confirms v1, v2 and v3 signatures. Ten payment shapes were checked against the real
database: confirmations 1 to 96 hours late, a confirmation before its debit, two and three real
payments each with a late confirmation, two accounts at the same balance, a lone confirmation, and a
payment straddling a statement boundary.

**Not verified: it has never been run on a phone.** There is no device and no emulator on the build
machine, so the screens are checked as rendered images and the logic as tests, not as a running app.
If something looks wrong when you install it, send a screenshot of the screen and the SMS that
caused it.

## Known, and going to 1.7.1

The app still works out which movement a bank alert and a card confirmation belong to by matching the
amount and how far apart they are, instead of recording it when the message arrives. Three
consequences:

- A payment the bank never alerted on can be hidden when an unrelated payment of the same amount sits
  nearby. This understates a total.
- A second, identical "payment received" message arriving more than one billing period after the
  first (32 days on a monthly card) is counted as a second payment. A confirmation that simply
  arrives late is not affected below that; two, five, nine and twelve days late all fold.
- Two cards from the same issuer sharing an amount can book one payment twice.

The cure is for the app to record which movement a message belongs to as it reads it, which is a
schema change. That is 1.7.1.
