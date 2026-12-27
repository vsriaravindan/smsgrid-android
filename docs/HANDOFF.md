# Handoff — current state

Read `AGENTS.md` first (rules, commands, traps) and `docs/DESIGN.md` (architecture, schema, the
money and card models). This file is the state of play: what shipped, what is broken, and what to
do when the owner reports something.

## Where the repo stands

- **Version**: `1.17.0+27` — all contacts + A–Z rail, scrolling Jio strip, neon sending/Jio, 120 Hz request. Previous release: `v1.16.0`.
- **Schema**: version 16 (v16 re-derives stored transactions + pending reminders; v15 added reminder travel detail columns `ref_no`, `vehicle_no`,
  `travel_class`, `coach`, `seat`, `from_code`, `to_code` and rebuilds pending auto reminders
  through the new extractor; v14 manual money corrections, card movement ids, reminder lead/recurrence,
  merchant rules and account labels; v13 numberless-card repair).
- **Tests**: ~900 Dart tests against real SQLite (`flutter test`), Robolectric Kotlin tests
  (`./gradlew :app:testDebugUnitTest`), `flutter analyze` clean, golden screenshots, plus the
  emulator workflow `.github/workflows/android-e2e.yml` (API 34 Pixel 6, integration test +
  screenshots + DB/logcat artifacts). Local machine still has no device or emulator; never claim
  physical-phone verification.
- **Verified how**: unit/widget tests, real SQLite, Kotlin Robolectric tests, golden renders,
  release APK manifest audit (`aapt2`), `apksigner verify`, and the GitHub Actions emulator run.

## What 1.17.0 changed (contacts, scrolling Jio, neon, 120 Hz)

- **Contacts picker** (`contact_picker_sheet.dart`, `sms_bridge.dart`,
  `MainActivity.kt`): bridge default limit 30 → 0; native `searchContacts` treats
  `limit <= 0` as unlimited; picker loads all contacts once and filters in Dart
  (`filterContacts`), 46-contact test proves no truncation; header count; fixed
  row extent 58; A–Z + `#` rail (`_AlphabetRail`, keys `alpha-<letter>`) jumps on
  tap/slide with letter bubble; queries with letters don't match digits.
- **Jio strip scrolls**: `_MessageList` takes `leading`, inbox passes
  `_JioDataBanner` there; removed from pinned Column. Neon styling on
  `_JioDataBanner`/`_JioHistorySheet` via `Neon` palette in `design.dart`.
- **Neon sending**: bottom compose plus (`shell.dart`), inbox compose icon,
  compose Send button, thread composer top hairline + send button, outgoing
  bubble border/glow + "You" label.
- **120 Hz**: `MainActivity.requestHighestRefreshRate()` sets
  `preferredDisplayModeId` and `preferredRefreshRate` to the highest supported
  display mode in `onCreate`. Compiles in release; no local 120 Hz device to
  measure.
- Tests: `contact_picker_test.dart` (46 contacts, C rail, name/number search,
  buckets), second Jio test (banner scrolls out of view); full suite green.

## What 1.16.0 changed (send flow)

- **Bottom plus button**: `AppShell._Bar` inserts `_BarComposeButton`
  (`Key('bottom-compose')`, tooltip `New message`) between Money and Due; opens
  `ComposeScreen` and refreshes counts on return.
- **Sent messages shown immediately**: `AppState.recordSentMessage()` ingests an
  outgoing row with `external_id = local_sent_<micros>`, direction `out`, read 1,
  bumps `dataVersion`; called from the shared `sendSmsNow()` helper after
  `bridge.sendSms` succeeds. `Store.ingestMany()` adopts a matching `sent_<id>`
  copy into that local row (same thread_key/body within 5 minutes) so the sent
  folder sweep never duplicates it; if the external id already exists it deletes
  the local row instead.
- **Conversation message box**: `SenderThreadScreen` has a bottom composer
  (`TextEditingController _input`, `Key('thread-send')` send button, inline
  `_sendError`); `_sendInline()` calls `sendSmsNow`, clears the box, reloads with
  `_load(initial: true)` and lands on the outgoing bubble. `_compose()` reloads
  when compose returns true. `ComposeScreen._send()` refactored onto the shared
  `sendSmsNow()` helper; permission handling unchanged.
- **EmptyState** padding 32→24 (fixes 1px test overflow).
- Tests: **929** pass UTC and Asia/Kolkata; `test/send_flow_test.dart` added.

## What 1.15.0 changed (Smart order removed, Jio daily data)

- **Smart order removed entirely**: deleted `SortMode` / `sort_mode` preference and
  `setSortMode` from `AppState`; removed the Settings → Ordering section and the
  inbox sort toggle; removed `Store.rerank()`, `Store.criticalCount()`,
  `Store.signalsFor()`, `rankSql`/`RankTier`/`RankSignals` from `core/sort.dart`
  (file kept for `groupRunsBySender()` and `kOverdueGraceMs`), and the
  "need you today" status tile. `Store.messages()` always orders
  `received_at DESC, id DESC`. `test/sort_test.dart` and
  `test/ordering_corpus_test.dart` were deleted; `store_test`, `qa_findings_test`,
  `render_screens.dart` and `tool/corpus_report.dart` updated.
- **Jio daily data**: new `lib/src/core/jio_data.dart` parser/summary and
  `Store.jioDataMessages()` query. `_JioDataBanner` + `_JioHistorySheet` in
  `inbox_screen.dart` show a compact strip at the top of the inbox with the
  printed daily quota, the percentage the latest alert states on a progress bar,
  used/left GB and last alert; tapping opens today + 14-day daily history.
  Verified against the export: 336 daily alerts parsed out of 353 JioPay
  messages (English + Tamil 50/90/100%); 17 non-daily (recharges, plan expiry,
  six 10 GB total-data-pack alerts) rejected. Tests in `test/jio_data_test.dart`
  and `test/jio_banner_test.dart`. Schema stays 16; no migration needed.
- **Tests**: 925 pass UTC and Asia/Kolkata; `flutter analyze` clean.

## What 1.14.0 changed (full-corpus accuracy audit on 3,267 messages)

- **INDBNK label**: `assets/rules.json` said IndusInd Bank for the Indian Bank
  header; now Indian Bank. Account rows and reason lines agree.
- **Classifier** (`lib/src/core/rules.dart`, `assets/rules.json`): `-P` DLT
  headers score promotion (+4) and their body transaction words are ignored as
  offer copy — all 358 `-P` rows become promotion. Added JioPay/JioPay mixed-case
  + BSNL SD/TN/CS service rules as transaction (8.5) so ~350 usage/service alerts
  stop landing in spam/promotion. Order rule accepts "deliver" so courier OTPs
  are orders; URL-only spam weight is 0 (a link alone is not spam); Gate
  margin alert rule is transaction; KYC-complete smishing rule is spam. Sender
  rules 112, body rules 42 (golden sanity counts updated).
- **Money parser** (`lib/src/core/money.dart`, `extract.dart`):
  `normalizeSmsBody()` strips zero-width joiners and NBSP before every parse;
  cooling-period / revoked-mandate notices return no transaction; removed the
  amount==balance reassignment that turned BPCL's ₹1,000 purchase into the
  ₹108.12 litre rate; `reversed` counts as refund; slice pocket transfers
  (`to slice … savings`) are credit transfers with `cash_flow = 0`; UPI fallback
  to transfer no longer applies to card purchases; BSNL bare-rupee bill amount
  parsed via "bill of/for 470.80". `ledgerSummary.credit` excludes transfer
  credits so internal pocket moves are not shown as "received".
- **Store** (`lib/src/data/store.dart`): `kSchemaVersion = 16`.
  `_applyV16` runs `_reconcileTransactionRules` (now re-derives amount, direction,
  kind, instrument, category, merchant, balance, limits, due, occurred_at, raw,
  cash_flow; inserts a row the old parser dropped, e.g. Equitas ₹6,000 credit
  whose balance was equal) and re-runs `_applyV15` to rebuild pending automatic
  reminders. `restorePayload` already runs `_applyV13` → the same reconcile, so
  restore/fresh ingest match (D7 test passes; gave that heavy test a 2-minute
  timeout).
- **AppState** (`lib/src/app_state.dart`): `kRulesRevision` stored in settings;
  `boot()` calls `reclassifyAll()` once when it changes, re-sorting stored
  messages without touching rows the owner corrected (confidence 1.0).
- **Tests**: `test/corpus_fixes_test.dart` gained 10 accuracy tests plus a
  schema-16 upgrade test (old slice ₹2 row + null-amount BSNL reminder repaired
  on reopen). Full suite 946 tests green in UTC and Asia/Kolkata.

## What 1.13.0 changed (Money and Due UX)

- **MoneyScreen**: reordered to Accounts total (sum of latest balances, top 3
  shown sorted by balance, expand all) → Cards (total owed caption, top 2 tiles
  on phone + View all, full column on wide) → Spending (range pills moved here,
  neutral `SPENT` figure, chart, categories, merchants) → Money moved (money in,
  paid to cards, loan instalments, net cash flow secondary) → Recent movements
  (8 rows + View all). Old `NET CASH FLOW` hero removed; helper `netCashFlowHero`
  stays for tests/consumers.
- **RemindersScreen**: `dueOverviewOf` pure summary + `_DueOverviewCard`
  (Still to pay total, active counts, overdue badge/amount tap → Overdue strip);
  header caption no longer duplicates counts; bill cards strip trailing amount
  from title and show amount right-aligned; travel rows get a Seat/Coach badge
  and fact line without duplicate seat text.
- Tests updated (`money_ui_test`, `money_cards_column_test`, `due_open_test`)
  and `dueOverviewOf` test added.

## What 1.12.0 changed (corpus audit on 3,267 messages)

- **extract.dart**: `parseDate` now maps Indian SMS wall time to a true epoch with IST offset
  (`kIstOffsetMs`); IRCTC chart parsing extracts PNR/train/coach/seat/class/from/to and
  departure; travel noise filter blocks cancellations/insurance/parcel/RWallet/redBus spends/food
  menu; travel requires a real departure date and is not merged across three days; bills use
  due-phrase-anchored dates (`_billDueDate`), known-issuer detection (`_knownIssuers`), promo and
  refund filtering; `today is last day` resolves to end-of-IST-day; OT P regex boundaries reject
  alphanumeric reference fragments; India Post S10 tracking + delivery-success status fixed.
- **money.dart**: failed/declined/cancelled movements drop unless a refund was actually credited.
- **store.dart**: schema v15 travel columns; `_upsertReminder` static, normalises issuer, folds
  travel by PNR/issuer only and bills by issuer within 3 days only when specific; v15 migration
  deletes fingerprinted pending auto reminders and rebuilds them (preserves settled/manual/no-fingerprint
  legacy rows).
- **UI**: Due fact line shows IST departure + coach/seat/train/class/route (2 lines for travel);
  Inbox travel banner uses `ref_no` and shows IST time + seat; `format.dart` adds IST label helpers;
  `AppState._formatDue` formats alarms on IST.
- **bank_names.dart**: `INDBNK` -> Indian Bank; body fallback adds SBM Bank/Indian Bank/etc.
- **Tests**: `test/corpus_fixes_test.dart` (+16 tests) plus updated due/bank expectations. 934 tests
  pass UTC and Asia/Kolkata. Corpus re-import: 3,267 messages -> 1,358 transactions, 29 reminders
  (25 bills + 4 IRCTC trips with seats), 304 codes, 333 card payments (was 53 reminders incl. 11
  travel with fake/folded ones and 3 duplicate ICICI bills; 308 codes; 1,360 transactions).

What still does not hold:

- Flight/booking messages without a date stay unreminded (a ticket with no journey time cannot be
  turned into a reminder honestly).
- IRCTC RAC/WL status is not parsed into its own field (seat/coach are still shown).
- Historical bills older than ten days remain in the pending table but are demoted out of the
  Current/Overdue counts (existing due-group rule).

## What 1.11.0 changed

- **SMS export/import** (`lib/src/data/sms_export.dart`,
  `lib/src/ui/messages_export_screen.dart`): export all messages (deleted/hidden
  excluded, inbox+sent, archived included) as restorable JSON or spreadsheet CSV.
  Import accepts SMSGrid JSON/CSV and SMS Backup & Restore XML; previews new vs
  duplicate counts, date range, senders before writing; previews use the same two
  dedupe keys as `ingestMany` (stable `smsx_...` id + content key). Imported rows
  go through `Store.importMessages` -> `ingestMany` -> `rerank`, `resolveDeliveredParcels`,
  `advanceRecurringReminders`; read/starred/SIM preserved; category/money/OTP/reminders
  re-derived by today's parser. Settings → Export & import messages; writer/reader
  injected on the screen for widget tests.
- `Store.exportMessages`, `previewSmsImport`, `importMessages`; `AppState.onMessagesImported`.
- Transactions CSV export is refused on SMS import with an explicit sentence.
- Tests: `test/sms_export_test.dart` (codec, store round-trip, dedupe, screen);
  golden `messages-export-390.png`.

## What 1.10.0 changed

- **Money corrections**: pencil on a movement opens `transaction_edit_sheet.dart` — category,
  merchant, kind (e.g. transfer), "remember category for this merchant" (`merchant_rules`), and
  remove/restore from totals (`transactions.excluded`, reversible). Manual rows carry
  `manual = 1` so v13 repair skips them.
- **Explicit payment identity**: every new `card_payments` row gets a `movement_id`; the
  `_kPaymentOwnsCash` guard trusts it, so the R8 Defect B "amount twin" limitation is fixed
  (two genuine same-amount payments both count; `card_fold_straddle_test.dart` updated).
  Legacy rows with NULL `movement_id` keep the old guard.
- **Unmatched repayments** can be listed (`UnattributedPaymentsScreen`) and assigned to a real
  card (`assignCardPayment`), re-filing cycle and dedupe key. A statement can be settled by hand
  (`settleCardCycle` inserts a `source='manual'` payment with an audit trail).
- **Background ingest**: receivers persist SMS in `PendingSmsStore` and, when the UI is not in
  the foreground, start a headless FlutterEngine running `lib/src/background.dart`. It parses,
  notifies (OTP or message), syncs reminder alarms and updates the home-screen OTP widget. A
  failed worker falls back to a raw message notification. While foregrounded, the existing
  six-second `AppState.drainPending` path ingests and notifies through Dart.
- **Reminders**: per-reminder `lead_minutes` (1h/3h/1d/3d), `recurrence = 'monthly'` spawning
  the next occurrence once, and notification actions Done / Snooze 1 day
  (`ReminderActionReceiver` updates SQLite and reschedules without booting Flutter).
- **Backup**: `last_backup_at` stored and shown in Settings/Backup screen with a 14-day warning;
  export arms a two-week native backup reminder (`BackupReminder`); passphrase strength hint.
- **MMS honesty**: `role_warning.dart` shows a pre-flight dialog before the default-SMS prompt at
  launch and on the Settings button. MMS is still not fetched/saved; never claim it is.
- **Labels & search**: `bankFromBody` + v14 backfill names banks when the sender brand is unknown;
  `latestBalances` merges spelling variants and supports custom account names
  (`account_labels`); inbox filters add date-window and amount-range filters; messages carry
  `SIM 1`/`SIM 2` from `sub_id` (`SimLabels`).
- **Spending & export**: DailySpendScreen has a "This year" month-by-month view
  (`spendByMonth`, `spendBetween`); Settings exports transactions CSV via SAF
  (`transactionsCsv`); home-screen OTP widget (`OtpWidgetProvider`).
- **Cleanup**: removed `Store.latestBalance()`/`cardLimits()` legacy queries and stale
  CodesScreen references; added `integration_test/app_flow_test.dart`, Android E2E workflow and
  `docs/TESTING.md`.

What still does not hold (1.10.0):

- MMS is not implemented; only warned about.
- Background engine is tested in Dart/Robolectric, not observed on a physical phone here;
  rely on the emulator workflow artifacts.
- Card payments with no `movement_id` (pre-1.10 backups) keep the older twin heuristic.
- Two cards from one issuer with a numberless payment alert still cannot be auto-attributed;
  use the unmatched-repayments assignment screen.
- A bill that is never paid still stays outstanding until manually settled.
- Month-end report/goldens drift with the wall clock; render in one pass when updating.

## What 1.7.0 changes (unreleased)

Read `docs/DESIGN.md` §"cash flow" first; the money model changed shape, not just behaviour.

- **A payment's identity is the account and the balance together.** Round five blocked the
  release on two accounts printing the same balance folding into one movement: ₹12,000 left two
  banks and the screen said ₹6,000. The fold now compares `balance_account` as well as the number,
  and treats a matching position on *any* row at the amount as a sighting of that row — so a bank
  re-sending an alert after another payment of the same amount no longer counts a phantom third.
  The movement-identity rule is written once, in `recordCardPayment`, and pinned by
  `test/card_fold_identity_test.dart`.
- **The v11 backfill reads the movement's best evidence.** A row 1.6.x created from the issuer's
  confirmation pointed at a message with no balance, so the upgrade kept `balance = NULL` and lost
  the next real payment — the defect the migration exists to repair. It now parses candidate
  sightings, inherits the balance and account from the best account-side sighting of that movement, takes
  `cash_at` from the account side only, and leaves `cash_message_id` NULL where no account-side
  sighting exists rather than naming a card-side message.
- **A card payment's balance evidence lives on the payment row.** The bank debit and the issuer's
  confirmation are two sightings of one movement; the printed balance used to be read off whichever
  message arrived first, so a morning confirmation erased the evidence and two real ₹6,000 debits
  were booked as one for up to 24 hours. `card_payments` now stores its own `balance`, the instant
  the money moved (`cash_at`) and which message's row counts it, so arrival order no longer decides.
  The Money tile windows that same instant, so the tile and the hero agree at a window boundary.
- **A movement's identity is its two sides, not the distance between them.** A confirmation carries
  no balance, so it used to be folded by a 24-hour window: a bank that debited on Friday and whose
  issuer confirmed on Monday left a permanent orphan, ₹6,000 left the account, the tile counted
  12,000 and the card's due was ₹6,000 low. It now folds when the amount, the card and the bill are
  the same and no credit of that size landed in between — a stopwatch decides nothing. The v11
  backfill uses the same rule, so a 1.6.x row whose only sighting is a weekend away keeps its
  balance. `_kPaymentOwnsCash` is the backstop: a row that owns no cash is a duplicate and never
  reaches the tile, the drill-down list or the card's `paid` total, while a confirmation that is the
  only sighting still settles its bill.
- **The Movements list reads one row per movement, like every total above it.** The list was
  fed by `transactions()`, which has a row per *message*, so a payment seen from both sides drew
  twice — "2 parsed", two −₹6,000 rows — under a hero of −₹6,000 and a card of ₹14,000 due. It
  now reads card payments from `card_payments` (the table the tile, the drill-down and the card
  already use) and merges them with the other rows, and the "N movements" caption counts that
  same list. The message itself is untouched: the inbox row, the SMS and the tap-through are
  exactly as they were, and a confirmation that is the only sighting of its movement is still
  drawn.
- **The category and merchant drill-downs use the tile's own predicate.** One constant
  (`_kSpendOnly`) now feeds the tile, the list and the header, so a ₹200 refund can no longer make
  Food read "₹700 across 2 entries" two taps from a ₹500 tile.
- **The "Paid to cards" drill-down states its real total.** The list is still capped at 400 rows so
  the screen opens promptly; the header now reads its count and total from the same aggregate the
  tile uses and says "showing the newest 400" rather than presenting the page as the whole.
- **Cash flow is a stored column**, not a formula: `transactions.cash_flow` says whether money
  actually left or entered a bank account. `cash_net` is the headline on Money, and card spending
  counts when the bill is paid. Every previous formula was wrong on at least one real card bill.
- **A message the owner sent is never parsed.** `direction = 'out'` rows are stored for the
  conversation and contribute no transaction, code, reminder or delivery. Before this, a text
  saying "I paid ₹4,500" moved the Money hero.
- **Hide means hidden** across every read, **blocking sticks and undoes**, **archive is reachable**
  from a pill, and mute/archive/block each have an undo in a snackbar.
- **Encrypted backup** to one `.sgrid` file (AES-256-GCM, PBKDF2 210k). **The file picker is not
  wired** — `BackupScreen.writer`/`reader` are null and the screen says so. Restored rows get
  `external_id = 'restored_<orig>'` so the next sweep cannot erase them.
- **Snooze** moves `notify_at` only, and Settings lists the three alarms that are really armed.

## The numberless card row (schema 13)

A card alert that names the issuer but no last four was filed on its own card row, and on a
two-ICICI-card phone that row collected both cards' bills and payments. Measured on the owner's
backup: `icici|null` held ₹97,818.62 of repayments against ₹32,975.40 of bill, printed as
**−₹64,843.22**, while 5005 showed ₹18,218.62 unpaid that it had in fact paid.

Three faults, three repairs:

| Fault | Repair | Where |
| --- | --- | --- |
| A bill reminder ("…is the last day to pay… kindly ignore if already paid") was booked as a repayment of its own bill — six rows, ₹1,43,476.98 | `paymentOf` refuses a message that only asks for money, using the same `money.dart` rule that already rejects it as a movement | `cards.dart` |
| A numberless restatement overwrote a named card's bill in the same cycle | `upsertCardBill` drops a numberless bill that repeats a named card's figure, and a numberless echo never replaces a named row's amount | `store.dart` |
| Restored backups and 1.8.0 databases keep the bad rows | `_applyV13` (schema 13) runs on upgrade **and** inside `restorePayload`: it drops reminder-rows, resolves a numberless row by the tail its messages name, folds it to the issuer's only card, and drops a payment another named card already counts | `store.dart` |

`cardCycles()` now reports `unaccounted` for any row whose `due − paid` would go negative, and the
Cards list and detail page say "Unattributed — see statements" instead of printing a figure.
`outstandingOf` floors at zero as a second line of defence. A row that is merely paid off is **not**
unaccounted: the flag fires only on a negative, or on payments with no bill for a card we cannot
name.

Measured on the owner's backup, both entry paths agree: no card reports a negative outstanding,
5005 keeps its ₹95,818.62 bill against ₹77,600 paid, and 2000 keeps its ₹32,975.40.

Four things were **written, measured, and removed** because they changed nothing — keep that in mind
before "fixing" them again: a wider `ensureCard` reuse branch (the lookup at the top already treats
NULL and `''` as equal), a bill deletion in `_dropDuplicatedRows` (the evidence fold resolves the row
first), a tail-naming update in `_applyV13` (same), and a doubled-mask widening in `money.dart`.
`python3 tool/prove_card_repair.py` re-reverts the live fixes and requires each test to go red.

## Four more, found by probing the same restore (D4–D7)

The three above were found by reading the screen. These four were found by asking the
backup one question it had never been asked: **does every stored row agree with what
today's rules say about the message that wrote it?** Each is measured, not inferred.

| Defect | Measured on the owner's backup | Repair |
| --- | --- | --- |
| **D4** A card the owner does not have. Every one of the 78 messages mentioning 7683 is a **Kotak Debit** purchase, OTP, limit change or decline; "Kotak Credit Card" appears in **0** of 3,265 messages. But msg 688 (\"Bill of INR 6940.16 for IDFC FIRST Bank Credit Card … use the Kotak Bank App\") was stored under `kotak|7683`, and its ₹6,940.16 is the same November statement msg 693 states for `idfc|0798` | `kotak|7683` held ₹6,940.16 of debt on a card that does not exist, and counted IDFC's debt twice. ₹69,748.55 overstated by ₹6,940.16 | `_reconcileRowIssuers`: for every bill/payment row with a message, re-read `cardOf(body)`; a differing issuer moves the row to the issuer's row (folding a duplicate statement instead of adding it). **Per row, never by deletion** — a real Kotak card must survive, and does |
| **D5** A debit-card purchase booked as a credit-card repayment. The merchant is called \"Freecharge **Payment** Techno\" and `_cardPaidRe` matches `\\bpayment\\b` anywhere in the body; the balance check could not save it because the balance is quoted separately | 3 rows, ₹6,028.32 — invisible twice: `cash_flow = 0` put them on no Money total, and `kind = card_payment` put them in the card's `paid` | `paymentOf` refuses a body that says \"debit card\" and names no credit card. `isCashFlow` now counts any debit-card alert as an account movement, so the money is visible instead of silent |
| **D6** A payment that failed credited as a repayment. `… bill payment of Rs. 2,000 did not go through. Try again` — its successful twin differs by three words and is in the same corpus | ₹2,000 the owner never paid reduced what they appeared to owe, and a `card_payment` row put it in Money's breakdown | `_failedPaymentRe`: did not go through / failed / declined / unsuccessful / could not be processed / cancelled |
| **D7** Restore and a fresh ingest disagreed about the same 3,265 messages | Restore ₹69,748.55 vs fresh ₹62,808.39. `card_payments` also landed differently; and 39 stored **spend** rows worth ₹53,322.89 carried `cash_flow = 0` from the old rule, so Money hid them; 9 rows the old parser mined from advertising (and the ₹1,997,000,000 junk row) existed only on the restore | Both paths now run the same repairs. `_reconcileTransactionRules` re-derives `kind`/`cash_flow` through `extract()` (sender gate included) and drops a row today's parser no longer reads as money. `test/card_d4_d7_test.dart` asserts the two paths agree **tile-for-tile**, on the `card_payments` split, on the stated-unattributed total, and on every Money figure |

`collection` note: D5 and D6 are also in `card_payments`, which is why the tile's `paid` was
inflated as well as the debt. Both tables were repaired together — a fix that removes a
repayment row and leaves `kind = card_payment` on the message is the same bug in a second place.

Final, measured: **5 tiles, ₹62,808.39**, `kotak|7683` gone (0 Kotak card rows), and
IDFC's ₹6,940.16 sits once on `idfc|0798` for 2026-11 (due ₹6,940.16, paid ₹2,000 — the
successful ₹2,000 from msg 553; the failed one from msg 554 is no longer counted).

`python3 tool/prove_card_repair.py` re-reverts **13** fixes and requires each test to go red.

## What the card list still got wrong after schema 13

The repair above stopped a numberless row printing a negative debt. Three further
defects put *wrong* debt on the same screen, all measured on the owner's backup:

| Defect | Measured | Repair |
| --- | --- | --- |
| **D1** One statement, two rows. The relayer's alert ("Bill of INR 32,975.40 for ICICI Credit card has been generated") and the issuer's ("bill ready for credit card 2000") are two `CardId`s, so one debt became two tiles | **5** statements, ₹42,479.29 counted twice; total positive outstanding ₹1,10,027.84 | `_dropEchoBills` deletes a numberless row's bill whose (issuer, cycle, amount) a named card already states |
| **D2** An IDFC statement filed under Kotak. `cardOf` returned the first issuer in a fixed preference order, and `\bkotak\b` sat above `\bidfc\b` — the relayer won by list position | 2 statements, ₹6,940.16 of IDFC debt on `kotak` | `_issuerOf`: the issuer named *before* the word "card" wins; `use the Kotak Bank App`, `-Kotak811`, `kotk.in` are delivery signatures and never issuer evidence |
| **D3** A row with no number drawn as a card | `icici|null`, `slice|null`, `rbl|null` — the ICICI one read as a fourth ICICI card | `cardCycles` draws only rows with a `last4` |

After all three: **6 cards, every one with a number, total ₹69,748.55.** The drop from
₹1,10,027.84 is exactly the ₹40,279.29 of double-counted debt (₹42,479.29 of echoes less
₹2,200 of payments that had been counted against them).

**That total was still wrong, in the same direction** — see D4–D7 below. Final figure:
**5 cards, ₹62,808.39.**

What still does not hold, stated plainly:

- **₹1,48,861.88 of repayments are recorded but no tile carries them.** Measured on the
  owner's backup: 174 `card_payments` rows (slice 169 / ₹1,40,408.88, icici 4 / ₹8,000.00,
  rbl 1 / ₹453.00) sit on card rows with no number, so `cardCycles` draws nothing for them.
  **0 of them duplicate a payment on a drawn card** — none of the ₹1,48,861.88 is
  double-counted, all of it is counted by nothing. The Cards list now states the count and
  the total in one sentence (`unattributedPaymentsLine`), which is the fix; *placing* them
  is not, and cannot honestly be: **0 of the 178** undrawn repayments name a card number in
  their own body. They read "Repayment of Rs.200 received for the slice credit card", full
  stop. Any rule that moves them is inventing evidence.
- **The brief's placement rule would have made it worse.** "Fold onto the issuer's single
  drawn card" fires for *no* issuer here — icici and slice both have two drawn cards — and
  where it would have fired it would have been wrong: the numberless slice row's November
  repayments are ₹86,732.63 against `8877`'s ₹7,059.25 bill, so folding them there prints
  **−₹79,673.38**, the exact bug three migrations removed.
- **A tile shows one cycle, so earlier repayments are on no tile by design.** The honest
  accounting is a decomposition, not a sum: ₹1,09,806.90 on current tiles + ₹1,94,863.51 on
  drawn cards in earlier cycles + ₹1,48,861.88 stated = **₹4,53,532.29**, every row. The
  real-backup test asserts this exact identity.
- **Six identical ₹200 slice SMS within 38 seconds are treated as six repayments.** Measured
  from the backup's own `external_id`s (`sms_11964`–`sms_11969`, 01:57 to 02:57 UTC on
  13-Nov): six separate messages, not one message arriving six times. They look like a
  duplicate blast, but nothing in the data says so, and deleting real repayments is worse
  than counting them.
- **`unaccounted`, `cardIsUnaccounted`, `kUnattributed` and `unaccountedExplanation` are
  deleted.** The flag could never be set, so the sentence it guarded was unreachable while
  the case it described happened 174 times. `unattributedPaymentsLine` + `unattributedPayments()`
  replace them with a figure that actually prints.
- **D2 changes 5 of 900 card messages**, and 2 of those are ambiguous: "Rs 1,005.40 sent from
  a/c xx1547 to ICICI Bank Credit Card Bill" now reads as an ICICI card movement (it is), but
  the debit left a *slice* account, so `cardPaymentsFor` will not find it under slice.
- **D1 only dedupes a bill against a *named* card's bill.** If both alerts in a statement are
  numberless, both remain.
- **No device, no emulator.** All of the above is `flutter test` and corpus measurement.

## The money-sender guard (1.8.0 work in progress)

`extractTransaction` used to take a body and nothing else, so *any* message from *anyone* could
become a transaction. The owner's phone carried
`sghkkbcrty $300000, -₹1,997,000,000 spent from your account` from `+917****6561` — a keyboard
smash with a joke figure — and it became a ₹199.7 crore debit. Three guards now stand over the
parse, in `lib/src/core/money.dart`:

| Guard | Rule | Where |
| --- | --- | --- |
| `moneySenderAllows` | A personal number is never money; a `-P` header is never money; a known brand in `kSenderBank` always is; an unknown sender needs one structural marker (tail, balance, limit, amount due, UPI handle, transaction/order reference) | `money.dart` |
| `isAmbiguousCurrency` | Two currencies and no `\|` joining them: refuse rather than pick one | `money.dart` |
| `kMaxTransactionAmount` | ₹10 crore — 100× the largest genuine row (₹1,14,995) | `money.dart` |

`extract()` forwards the sender; `Store._ingestInTxn` passes `record.sender`. The brand list is
`kSenderBank` in `bank_names.dart`, reused, never copied — so a brand added there is trusted by
the money parser the same day, and `test/sender_guard_test.dart` fails until that brand has a
money row.

Measured over the owner's 3,265 messages, re-ingested through the real store:
1405 money rows → 1329, of which **76 removed**: the junk row, 70 `-P` marketing rows, and 5 real
but defensively-parsed rows with no structure at all (`AD-CSHfre-S`, `VA-GYFTRR-S`,
`AD-iPaytm-S`, `JD-CRDSSN-S` — all cashback, gift-code, EMI-reminder or
"payment successful" notices that name no account, balance or reference). `AX-INDANE-S`'s genuine
₹963 gas receipt is kept by the order/consumer-reference marker. Every fixed dollar-amount figure
in the change is a test fixture; the only real numbers are the corpus measurements.

`python3 tool/prove_money_guard.py` re-reverts each of the seven fixes and requires its test to go
red; `flutter test tool/money_guard_report.dart` re-measures the corpus.

## Known limits, stated plainly

- **No device and no emulator.** Nothing below is proven to work on a phone: the SMS provider reads
  (`content://sms/inbox`, `/sent`), SAF save/open, alarms firing on the minute, notification
  channels, and every tap.
- **The backup file picker does not exist yet.** The container, the codec and the restore logic are
  tested end to end; the system picker is one named function per direction, unwired.
- **A card payment restated on two different days folds only when the balance proves it.** `card_payments`
  folds the two sides of one payment (the bank debit and the card's confirmation), and folds them even
  when one message omits the card's last four digits — the dedupe key is built from the resolved card
  row. For a *restated* debit, the discriminator is the running balance: the same debit announced twice
  reports the same balance to the rupee, while two genuine payments of the same amount leave different
  balances. An alert with no balance line cannot be told apart from a second real payment, so it counts
  as one — losing a real payment is the worse error. Pinned in `test/qa_findings_test.dart` (D8).
- **Two cards from one issuer can book one payment twice.** When the alert names no last four, a
  debit "towards ICICI Credit Card payment" cannot be attributed between two real ICICI cards, so it
  is not folded onto either of them: the card's own confirmation stays on card XX5005 and the debit
  books on a third, numberless card row. The owner sees one ₹6,000 payment listed twice — "Paid to
  cards" ₹12,000 under a Money hero of −₹6,000. This is the accepted price of refusing blind
  adoption, which closed the worse bug (a numberless alert renaming a real card); it is the same on
  `29eb9b9` and is deliberately not re-fixed.
- **A payment seen from one side only is hidden by an unrelated twin of the same amount.**
  `_kPaymentOwnsCash` decides a cash-less row is a duplicate when another row of the same amount,
  on the same card owns cash within the card's statement period. That is an *amount* test, not an
  identity test, and it can only hide a row that owns **no** cash: a row recorded by hand and a row
  the bank's debit already owns are both counted before the twin subquery runs, so a real debit
  never disappears behind a confirmation. What does get hidden is a real movement seen from *one*
  side only — an issuer's confirmation with no bank alert behind it, or an alert that printed no
  balance — when an unrelated movement of the same amount owns the cash nearby. Two real ₹5,000
  payments two hours apart, one reported by the bank and one only confirmed by the issuer, read as
  ₹5,000 paid where ₹10,000 left the account — understated, the direction that hurts. Timing
  cannot repair it (the two sightings are hours apart, exactly like a genuine confirmation and its
  debit); the repair is for the writer to record which movement a row belongs to, so the reader can
  reflect that decision instead of re-deriving one. That is a schema change.
  Pinned as a known limitation — not fixed — by
  `test/card_fold_straddle_test.dart: R8 Defect B an amount twin is not an identity`.
- **FTS5 search is deliberately absent.** Android's system SQLite has no FTS5 before API 30 and
  minSdk is 24; bundling a native SQLite adds build risk to fix a 16 ms search at 15k rows.

## What 1.6.0 added (and why it exists)

| Owner's report | Fix |
| --- | --- |
| "It has to send, and ask for contacts" | Compose with contact picker, names instead of numbers, multipart send, writes to the phone's Sent folder |
| "Cards under money, but I can't get to them" | Cards section built from the card tables; every tile opens a detail page |
| "Show older SMS from the same sender, like a chat" | `SenderThreadScreen`, opened from the avatar or sender name |
| "Touching a transaction does nothing" | Every money row opens its source SMS; a row with no message shows the parsed fields |
| "Chart should show history, and a proper graph above it" | `DailySpendScreen`: 90-day chart + average/peak/active days, then the day list |
| "Only one account balance is shown" | `latestBalances()` — one row per account, cards excluded |
| "IRCTC/RedBus booking should banner" | Carrier brands added; AbhiBus was being read as an *appointment* |
| "Still shows last month's card bill" | Payments now file against the bill they pay; v8 re-files old ones; settled + 10 days → "awaiting next statement" |
| "Overdue should be separate; only current by default" | Due buckets with a ten-day grace, overdue first, older demoted to neutral history |
| "Set as default still does nothing" | The app now learns the outcome (`roleRequestReturned`) instead of guessing |

Two bugs the work uncovered, both now fixed and tested:

- `transactions()` aliased the joined message's category over the transaction's own, so **every
  spend row displayed "transaction"** as its category.
- `recordCardPayment` keyed the cycle by the payment month, so a bill paid in the following month
  never cleared.

## Known limitations and the next things to do

Ordered roughly by value, with enough detail to start without re-deriving it.

1. **Account labels are only a tail.** Money shows `XX4321`, `XX7742`, … because
   `money.dart` extracts the masked number and drops the bank. The owner asked for "all savings
   accounts"; the balances are right but the labels are weak. Fix by carrying the bank name from
   the message (`instrumentOf`/`_accountOf` in `core/money.dart`) or by joining the source
   message's sender in `latestBalances()`. Add cases to `test/money_data_test.dart`.
2. **The default-SMS role is still device-dependent.** The manifest is correct and audited; the
   request chain and diagnostics are in place. What is unknown is what the owner's phone does.
   **Ask for the `Last attempt:` line from Settings → Messages** before touching this again —
   it names the code, the current handler and the resolver. If `returned:not_default` comes back
   with a resolver present, the phone dismissed the sheet; if there is no resolver, the role UI is
   missing and only Settings works.
3. **`CodesScreen` is dead.** It is reachable only from `test/render_screens.dart`
   (`codes-390.png`); the app renders live codes at the top of the inbox. Either delete the screen
   and the golden, or wire it somewhere. Do not leave it as a screenshot of nothing.
4. **`Store.latestBalance()` and `Store.cardLimits()` are legacy.** Money uses
   `latestBalances()` and `cardCycles()`; these two survive only because `test/store_test.dart`
   calls them. Remove both plus those assertions, or fold them into the new queries.
5. **MMS is not supported by design.** Do not claim otherwise. While SMSGrid is the default app,
   a picture message is not fetched; the receiver notifies that it was not saved.
6. **Goldens drift with the wall clock** (`render_screens.dart` seeds relative dates). Regenerate
   in one pass; expect unrelated PNG churn and say so.
7. **Play distribution is still gated** on SMS permissions. The default-handler surface now exists
   (which strengthens the exception case), but an inbox organiser is not on Play's listed
   exceptions. Sideload / F-Droid / Galaxy Store work.
8. **A card bill that is never paid stays outstanding forever**, which is correct but noisy after
   months. If the owner reports it, the fix is a carrier/carry-forward notion, not hiding an
   unpaid debt — think before touching it.

## How to handle the next owner report

1. **Reproduce in a test, not by guessing.** Put the exact SMS text in the closest file:
   money/amount/instrument → `test/bank_test.dart`; card identity, bills, payments →
   `test/cards_test.dart`; bill/travel/appointment/delivery → `test/reminder_test.dart`;
   queries → `test/store_test.dart`. Run it, watch it fail, then fix.
2. **Ask which screen they were on.** The same parse can look wrong in three places: a row, a
   drill-down, a detail page. The row level is `inbox_screen.dart`, the money level is
   `money_screen.dart`, the totals are `money_detail_screen.dart`.
3. **Check the golden for the screen you touched** after fixing; the screenshots are the only way
   to see a layout regression here.
4. **Do not "fix" a number by hiding it.** The history is: a limit read as a spend, "Credit Card"
   read as the verb "credit", a lender's "we received your payment" counted as income, a payable
   reminder counted as spending, four cards becoming fourteen. Each was a real bug in the model,
   not a display problem.

## Release state to keep in sync

When you cut the next release, update: `pubspec.yaml` version, this file's "Where the repo stands",
and the table above if the release fixes owner-reported items. The release notes should always
separate **what changed** from **what was not verified** — that distinction is the one thing that
keeps this project honest, because nothing here has ever run on a phone.
