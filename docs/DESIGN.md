# SMSGrid — design and data model

This is the deep document: how a message becomes a row, what each table means, and which rules
are load-bearing. `AGENTS.md` has the workflow and the traps; `docs/HANDOFF.md` has current state.

## 1. The model in one paragraph

SMS is the only input. Every incoming message is classified (Personal / Transactions / Orders /
Promotions / Spam) and then mined for entities: money movements, one-time codes, obligations
(bills, travel, appointments) and parcels. Everything is stored locally in SQLite, and every
screen is a query over that store. There is no server, no account and no model: the classifier is
rules, and the money parser is arithmetic over text. A derived legacy column
`messages.rank_tier` remains in the schema from the removed smart order; the inbox is
strictly newest-first, and the card tables are precomputed statement state.

## 2. Data flow

```
Android                                     Dart
─────────────────────────────────────────────────────────────────────────────
content://sms/inbox  ──readInbox──▶  SmsBridge.readInbox ──▶ AppState.syncInbox
SmsReceiver (buffer, app alive) ─drainPending─▶         (batch, one transaction)
                                                        │
                                                        ▼
                                              Store.ingest / ingestMany
                                                        │
                            ┌───────────────────────────┴─────────────────────┐
                            ▼                                                 ▼
                 RulesEngine.classify()                        extract() entities
                 (rules.json + user rules)                     (dates, codes, reminders,
                            │                                   deliveries)
                            ▼                                                 ▼
                 messages.category / confidence               transactions · codes ·
                                                               reminders · deliveries
```

Reads are direct SQL through `Store`; `AppState` holds the loaded lists and counts and calls
`notifyListeners()` so the shell rebuilds. There is exactly one `AppState` per app.

Two ingestion entry points matter:

- **Not the default SMS app**: `SMS_RECEIVED` → `SmsReceiver` buffers in-process → Dart drains it
  via `drainPending`. The system's own SMS app stores the message.
- **Default SMS app**: `SMS_DELIVER` → `SmsDeliverReceiver` writes to `content://sms/inbox`
  itself (nobody else will), buffers for Dart, and **posts the notification immediately in
  Kotlin** (`Notifier.notifyArrival`, with a conservative `OtpQuick` Copy-code action). The
  headless Flutter engine then parses/stores/widget/reminders only — it never notifies, so an
  arrival cannot alert twice or wait on engine startup. Android also sends `SMS_RECEIVED` to
  other apps holding RECEIVE_SMS even when SMSGrid is default; Settings → Messages lists them
  and links to their notification settings.

`AppState.syncInbox` always does an incremental ContentResolver sweep from the newest local
timestamp minus a minute of overlap (ids make re-reading harmless), with a full sweep every
`kFullSweepEvery` (24h) and on first run. Reads are paged with a `(date, _id)` keyset cursor
(`SmsQuery.selection`), so an inbox larger than one page is walked to its end, reconciled and
then stamped as swept — the old single capped read never finished on a 3,000+ message mailbox
and re-ran the full sweep on every launch instead. `ingestMany` preloads known `external_id`s
in batches, so a sweep of thousands of already-stored rows costs a handful of queries.
`ingest` is keyed on `external_id` (`sms_<platformId>`), so overlapping sources never duplicate
a message. A full sweep reads the newest `kFullSweepMaxMessages` (3,000) rows only and stamps
itself once that window is read; it reconciles only when the whole inbox fits in the window.
Launch and resume run only the incremental sweep; a due full sweep is deferred by AppState for
eight seconds, and `syncInbox` feeds `ingestMany` in batches of 100 records so each transaction
commits quickly and queued UI reads run between batches. The shell keeps visited tabs mounted
(`IndexedStack`); screens reload silently when `dataVersion` changes.

## 3. Schema (version 22)

`kSchemaVersion` in `lib/src/data/store.dart`. **Bump it and add a `_applyVN` branch for every
change.** `_create` builds the current shape by running v1 + each `_applyVN`, so a fresh install
and an upgrade converge.

### Core tables (v1)

| Table | Notable columns | Uniqueness / indexes |
| --- | --- | --- |
| `threads` | `address`, `name`, `last_at`, `category`, `muted`, `archived` | `address` UNIQUE |
| `messages` | `external_id`, `thread_id`, `sender`, `body`, `received_at`, `direction`, `sim`, `category`, `confidence`, `starred`, `read`, `archived`, `blocked`, `deleted`, `raw_meta`, `created_at` | `external_id` UNIQUE; indexes on `thread_id`, `received_at DESC`, `category` |
| `codes` | `message_id`, `code`, `purpose`, `expires_at`, `used` | index `(used, expires_at)` |
| `transactions` | `message_id`, `direction`, `amount`, `currency`, `account`, `merchant`, `category`, `balance`, `occurred_at`, `raw` | index on `message_id` |
| `reminders` | `message_id`, `kind`, `title`, `due_at`, `amount`, `status`, `notes`, `created_at` | index `(status, due_at)` |
| `deliveries` | `message_id`, `courier`, `tracking_id`, `status`, `eta`, `merchant` | index on `message_id` |
| `user_rules` | `kind`, `pattern`, `category`, `weight` | — |

Every list query filters `deleted = 0` and orders by `received_at DESC, id DESC`.
`messages.rank_tier` is a legacy v2 column kept for schema compatibility and is no
longer written; the smart order was removed in 1.15.0.

### Added later

| Version | Change |
| --- | --- |
| v2 | `messages.rank_tier`; `threads.blocked`; `reminders.fingerprint/issuer/paid_at/source/notify_at`; `settings(key,value)` |
| v3 | indexes for the live ranked list, plus reminder dedupe |
| v4 | money model: `transactions.kind/instrument/method/available_limit/due_amount` |
| v5 | content index `(sender, received_at)` |
| v6 | `cards`, `card_bills`, `card_payments` (see §6) |
| v7 | **data repair**: fold legacy phantom card rows (no schema change) |
| v8 | **data repair**: re-file repayments under the bill they paid (no schema change) |

v7 and v8 are data migrations, not column changes. They run once per database because they are
gated on `from < N`, and both are written to be idempotent (a second run is a no-op), which is
what `test/card_merge_test.dart` and the idempotence test assert.

### `cards` / `card_bills` / `card_payments` (v6)

```
cards(id, issuer, last4, label, cycle_day, created_at, UNIQUE(issuer, last4))
card_bills(id, card_id, cycle_key, due_amount, minimum_due, due_at, statement_at,
           message_id, updated_at, UNIQUE(card_id, cycle_key))
card_payments(id, card_id, cycle_key, amount, paid_at, source, dedupe_key,
              message_id, UNIQUE(card_id, dedupe_key))
```

`cycle_key` is `YYYY-MM` and always means **the month a bill's due date falls in** — never the
month a payment was made. `message_id` is the evidence trail: the migration and the card detail
page both read the SMS behind a row through it.

Which bill a payment paid (`cycle_key`) and whether two messages are one payment are **different
questions**, and only the second decides identity. A payment's identity is the amount, the card, the
cash owner and the distance between the two sightings; the distance is the card's own statement
period (`_kCardPeriodMs`, the modal gap between its due dates, clamped a week to 62 days). `cycle_key` is
assigned by the nearest due date, so a debit at 23:50 and its confirmation at 00:10 can land under
two different bills; folding on that split one payment into two, and so did a reader that asked for a
matching `cycle_key`. `_paymentMatchWindowMs` and `_kPaymentOwnsCash` both read the one period
expression so the writer's fold and the reader's duplicate test cannot disagree again.

### v14 additions (1.10.0)

- `transactions.manual` / `excluded` — owner edits and reversible removal from totals.
  Every reading query filters `excluded = 0`; `_reconcileTransactionRules` skips `manual = 1`.
- `card_payments.movement_id`, `manual` — explicit movement identity for new rows;
  `assignCardPayment` sets `manual = 1`; `settleCardCycle` inserts a manual payment.
- `reminders.lead_minutes` (default 1440) and `recurrence` (`monthly`).
- `merchant_rules(merchant_key, category)` — learned categories applied at ingest.
- `account_labels(account_key, label)` — custom account names (key from
  `accountKeyOf(bank, tail, instrument)`).

### Background ingest (1.10.0)

`SmsReceiver` / `SmsDeliverReceiver` persist arrivals through `PendingSmsStore` and call
`BackgroundIngest.schedule`. When `BackgroundIngest.isForeground` is false, a second headless
`FlutterEngine` registers plugins and runs `backgroundMain()` from `lib/src/background.dart` over
the `app.smsgrid/background` channel (`drainQueue`, `notifyCode`, `notifyMessage`, `sync`,
`updateWidget`, `done`). It opens the same SQLite DB, ingests, notifies, syncs alarm schedules and
updates the OTP widget; any failure invokes `done {failed:true}` so native posts a plain message
notification. In the foreground, `AppState.drainPending` keeps draining every six seconds and
posts the alerts from Dart. `notified_codes` in settings deduplicates OTP notifications across
processes.

### SMS message export / import (1.11.0)

`data/sms_export.dart` is a pure codec for three text shapes: SMSGrid JSON
(`kind: sms-export`, version 1), SMSGrid CSV (`sender,date,direction,read,starred,sim,category,body`,
UTC ISO dates), and SMS Backup & Restore XML `<sms address date type body read .../>`
(entity decoding; `type=2` = sent; malformed rows counted as ignored). A transactions
CSV is rejected with a specific sentence because it has no message body. Every
exported message gets a deterministic `smsx_...` external id from direction, timestamp,
sender and body, so importing the same file twice dedupes by id or content key. Imports
re-run `ingestMany` (classifier + entity extraction) and then `resolveDeliveredParcels`,
`advanceRecurringReminders`, `rerank`; read/starred/SIM are copied from the file, hidden
(`deleted=1`) rows are never exported, MMS is not included, and the system SMS provider
is never modified.

### v16 (1.14.0)

Re-derives every non-manual transaction row from its message (amount, direction,
kind, instrument, category, merchant, balance, limit, due, cash_flow) and inserts
rows the old parser dropped; rebuilds pending automatic reminders through the
current extractor. Restores run the same repair through v13/v16. A rules
revision in settings triggers a one-time `reclassifyAll()` on boot.

### Inbox layout pass (1.27.0, no schema change)

The inbox journey banner is a structured ticket card: header (badge, title,
`View SMS`), itinerary row (time/countdown/date column beside the route in
display type, train name underneath) and a tinted facts grid (`_TicketFact`
tiles for status, class, coach, seat, berth, boarding, train, chart) beside a
time-left tile (`TravelRemainingTile`: days left on later calendar days; live
`HH:MM:SS` ticker when departure is today) in `inbox_screen.dart`. The facts
grid is measured inside its padding so its columns cannot wrap early. The
journey card and Jio strip are passed as the
`_MessageList.leading` column so they scroll with the list; the header and
filter row stay fixed. `countLabel()` in `format.dart` supplies Indian digit
grouping for counters and filter pills. 1.27.1 folds the unread figure into
the header caption (`12,576 messages · 4,682 unread`) and removes the separate
two-tile counter strip entirely. No schema or parser changes.

### v20 (1.26.1)

No schema shape change: the bump re-runs `_backfillTravelDetails` once so
travel reminders stored before the compact IRCTC booking parser gain their
class, coach/seat, route and boarding point. The compact format
(`PNR:…,TRN:…,DOJ:dd-mm-yy,CLS,FROM-TO,DP:hh:mm,Boarding at X only,` then
`PASSENGER,COACH SEAT`) has unlabelled comma/newline tokens, parsed by
`_compactClassRe`, `_compactRouteRe` and `_compactSeatRe` in `extract.dart`.

Station codes are rendered through `lib/src/core/rail_stations.dart`, a bundled
`kRailStations` map of 10,730 codes to readable station/city names generated
from the combined DataMeet Railways (CC0), IamYVJ (MIT) and Wikidata (CC0)
dataset via `shrinivas-sn/india-railway-stations-api` (fetched 2026-12-06).
1.26.2 restored the 346 real codes the first generator dropped because their
dataset name was the code in capitals (Okha, Bhuj, Beas, Puri, Rewa, Durg,
Ajni, Barh, …) plus the one-letter codes (R Raipur Junction, G Gondia Junction,
J Jalna, S Shrirangapatna, Y Yeliyur, D Deula, F Divine Nagar Halt, H
Venkatagiri Kote Halt); `_compactRouteRe` and `_boardingPoint` accept them.
`travelDetailBits`
and the message-detail Ticket details card use `railStationName()` for route
and boarding point; unknown codes stay as the raw code.

### v19 (1.26.0)

Adds the remaining IRCTC ticket details to `reminders`: `boarding_point`,
`chart_status`, `berth`, `train_name`, `ticket_status` (alongside the v15
`ref_no`, `vehicle_no`, `travel_class`, `coach`, `seat`, `from_code`,
`to_code`). The v19 migration adds the columns and re-derives every stored
travel reminder from its source message once, so an existing PNR gains its
boarding point/chart status on upgrade; backup restore runs the same refresh.
The v15 re-parse also checks for these columns so a pre-v15 database upgrading
in one pass can write them. Display uses explicit labels (`Class 3A`,
`Coach B5`, `Seat 11`, `Board TJ`, `Train 22676`, `Chart Prepared`) on the
inbox banner, board row, Tracker trip-card chips and message-detail Ticket
details card, so a coach code like S1/A3/B2 is never read as a seat number.

### v18 (1.24.0)

`bookings` (fingerprint UNIQUE, message_id, brand, category, ref, detail,
from_place, to_place, url, event_at, created_at) holds booking/outing SMS that
are not dated journeys — BookMyShow, RedBus, District, TicketNew, IRCTC UTS and
other travel apps (`lib/src/core/bookings.dart`). Rows are derived from messages:
the v18 migration backfills from stored SMS, restore re-parses, hiding the
source message hides the card, and a booking restated by two senders folds by
fingerprint. A booking with a future event date becomes a travel reminder
instead (departure alarm included). Bookings are never exported in backups
because they are re-derived.

### v17 (1.23.0)

`idx_messages_live_order (deleted, blocked, received_at DESC, id DESC)` lets the
inbox's first page stream from the index instead of sorting every live row in a
temp B-tree. Every connection also sets `PRAGMA busy_timeout = 5000` (the
foreground engine, the background-ingest engine and native receivers share the
file), and notification ids are namespaced per kind so reminder, OTP and
message cards cannot overwrite each other.

### v15 (1.12.0)

Reminder travel detail columns: `ref_no`, `vehicle_no`, `travel_class`, `coach`, `seat`,
`from_code`, `to_code`. Migration rebuilds pending fingerprinted auto reminders from the
message table through `extractReminder` with the new rules. `extract.dart` date/time parsing
converts Indian SMS wall times to epoch via IST (+05:30). Travel reminders are identified by
PNR/flight (issuer `pnr:...`/`train:...`) and never near-merged across dates; bills fold by a
known issuer and due date near the due phrase. Use `istWallClock`/`format.dart#istDateTimeLabel`
when printing ticket times so emulator/UTC devices show the same clock as an Indian phone.

## 4. Money model (`lib/src/core/money.dart`)

A single "amount plus verb" is not enough. The original parser produced three specific lies, each
now a test:

1. `Rs.100 spent on ICICI Bank Credit Card XX1234. Avl Lmt: Rs.99,900` read as a **₹99,900 debit**
   — the available limit was taken as the amount.
2. `ICICI Bank Credit Card XX1234: Rs 1,499 spent at AMAZON` read as **income**, because "Credit
   Card" contains the word "credit" and appeared before the verb.
3. `Payment of Rs 5,000 received on your Credit Card` read as a **spend**, so paying a bill
   inflated the month's total.

So a money event separates four things:

- **instrument** — `credit_card`, `debit_card`, `bank_account`, `wallet`, `upi` (`Instrument`).
- **kind** — `spend`, `income`, `card_payment`, `wallet_topup`, `refund`, `transfer`, `withdrawal`,
  `loan_payment` (`TxKind`). Spending totals only sum `kind == 'spend'`; card and loan payments
  are money out but not spending, and are shown separately.
- **the amount that moved**, found by proximity to the verb on either side.
- **the numbers that are not the amount** — `availableLimitOf`, `balanceOf`, `dueAmountOf`, each
  its own column and its own UI tile.

Two techniques are load-bearing and must not be removed:

- **Masking.** Instrument phrases and non-transaction clauses are replaced with **spaces of the
  same length**, so every index still lines up with the original body. That is how "Credit Card"
  stops being the verb "credit".
- **The rupee sign.** The real amount requires `Rs`/`₹`/`INR`. Bare numbers are only accepted
  behind an explicit label ("Avl Bal 45,000", "minimum due 921"). Without this, card tails,
  reference ids and `call 18001080` become transactions.

**Payable ≠ spent.** A bill *reminder* is recognised by a payable phrase ("last day to pay",
"kindly ignore if already paid") **and** the absence of a completed-movement verb. "pay now to
avoid late fee" is deliberately not a payable phrase, because real purchase alerts say it too.

`transactions()` joins the source message and exposes `message_id_ref` plus `message_category`
(the message's own category — **not** `category`, which is the spend category; aliasing the two
made every row read "transaction").

## 5. Classification and inbox order

`RulesEngine` (`core/rules.dart`) loads `assets/rules.json`: ordered rules of sender pattern and
body pattern with weights and a category. User rules (`user_rules`) are applied through the same
evidence model, so a user correction can override a default without a rebuild.
`test/golden_test.dart` compares the Dart engine against the Python reference corpus in
`test/fixtures/golden.json` (regenerated by `tool/make_golden.py`); any category or confidence
drift is a hard failure.

The inbox is strictly newest-first (`received_at DESC, id DESC`), grouped by calendar day;
consecutive rows from one sender are collapsed by `groupRunsBySender()` in `core/sort.dart`. The
old smart-order tiers, `Store.rerank()`, `SortMode` and the "need you today" stat were removed at
the owner's request in 1.15.0. `kOverdueGraceMs` (10 days) stays in `core/sort.dart` and is shared
with the Due screen, so "past due" means one thing everywhere.

### Jio daily data (`core/jio_data.dart`)

JioPay sends daily usage alerts at percentage thresholds (50%, 90%, 100%) in English and Tamil.
`parseJioDailyAlert()` reads the percentage from the SMS text and the daily quota from the
printed label (`Daily Quota`, `Daily Data Quota`, `Daily quota as per plan`, Tamil
`தினசரி … ஒதுக்கீடு/கோட்டா`, `திட்டத்தின் படி டேட்டா`) — rejecting total-data packs and
available-data alerts. `summarizeJioData()` groups alerts by local day (newest alert wins; English
and Tamil twins share the day), keeps the plan quota, and returns today's reading plus recent
history. The inbox strip and history sheet only read from that summary; with no alert today the
bar sits at 0 after the daily reset and names the last alert.

### PNR Status SMS cost advice (`core/sms_plans.dart`, `assets/plans.json`)

The PNR Status button sends one SMS to 139, so its confirmation needs to tell the owner
whether that message is free or charged. `PlanCatalog.fromJsonString()` loads the bundled
offline catalog (`assets/plans.json`, 318 unique prepaid plans fetched 2026-12-31 from the
official Jio, Airtel and Vi listings: 136/57/125; Airtel and Vi circle-specific packs are
the Tamil Nadu circle). Every entry carries price, validity, daily data, voice, parsed SMS
allowance and `base_plan` — data add-ons, top-ups and roaming packs are not base plans and
never replace the active plan's SMS allowance.

`advisePnrSms()` scans `Store.smsPlanMessages()` newest-first and:
1. takes the latest successful base-plan recharge (skipping add-on wording and expired
   recharges; an expired newest recharge does not fall back to an older plan);
2. otherwise an operator plan-expiry reminder (price + validity + daily data);
3. otherwise daily data-quota alerts only when every matching base plan agrees on the SMS
   allowance (so Jio 2.5 GB/day implies 100 SMS/day without guessing a price);
4. otherwise the operator with no plan, or unknown.

`SmsPlanAdvice` turns that into the dialog copy (`Free SMS within India` + plan + allowance,
or `Standard SMS charges apply.`) and a `rememberKey` persisted beside
`pnr_send_remember`, so a remembered choice is skipped only while the plan/free-SMS state is
unchanged. Carrier detection uses the operator service sender brands plus narrow body
patterns (Jio number/MyJio/Team Jio, Airtel number/plan, Vi number/MyVi/Vodafone Idea) and
deliberately rejects JioHotstar/JioMart and Airtel Payments Bank messages. The 139 send
passes `defaultSimSubscriptionId` through `sendStatusSms`, matching Compose.

### Contacts and refresh rate

`ContactPickerSheet` loads the complete phonebook (`searchContacts('', limit: 0)`;
native treats a non-positive limit as unlimited) and filters in Dart by name or
number. The A–Z rail (`_AlphabetRail`) maps touch Y to the nearest present letter
and jumps the fixed-extent (`58 px`) `ListView` to that contact's index.
`MainActivity.requestHighestRefreshRate()` requests the display mode with the
highest refresh rate (`preferredDisplayModeId` + `preferredRefreshRate`) in
`onCreate`.

### Outgoing messages and sending

`ComposeScreen` and the composer at the bottom of `SenderThreadScreen` share
`sendSmsNow()` (`ui/compose_screen.dart`): request SMS permission, call
`SmsBridge.sendSms`, then `AppState.recordSentMessage()` writes a local outgoing
row (`external_id = local_sent_<micros>`, direction `out`, read 1) so the bubble
appears at once even when the native `content://sms/sent` insert is refused or
not yet synced. On a later sent-folder sweep, `Store.ingestMany()` folds a
`sent_<id>` row with the same thread key, body and a received time within five
minutes into the local row (taking the provider external id) rather than
storing it twice. Outgoing rows never extract codes, money, reminders or
deliveries (`_ingestInTxn`).

## 6. Cards (`lib/src/core/cards.dart` + store)

The problem is **identity**, twice over: which card, and which event.

### Card identity

`CardId(issuer, last4, label)`, key `issuer|last4` (or `issuer|label` when there is no tail).
The tail is only taken when it sits next to the word "card" (`card\s*(no|number)?\s*(xx)?(\d{4})`),
because `Rs 500 debited from your ICICI Bank A/c XX3202 towards credit card XX5005` contains two
tails and only one is the card.

`ensureCard` looks up `(issuer, COALESCE(last4,''))`, and for a **numberless** message attaches to
the issuer's existing card only when the issuer has exactly one. Minting a card per numberless
alert is how four real cards became fourteen.

### Bill identity

One bill per `(card, cycle)`. Three merchants announcing the same bill update one row instead of
adding three debts. The newer announcement wins (`updated_at`, then the larger amount).

### Payment identity

One repayment per `(card, amount, day)` — the bank's debit and the card's credit are two views of
one payment, so they fold into a single row. `dedupe_key = '<cardKey>|<amount>|<day>'`.

The cycle a payment belongs to is **the bill it pays**, found by looking for a bill whose due date
is within 45 days before or 15 days after the payment. Keying it by the payment's own month is a
bug that shipped: a December bill paid on 2 January landed in January and the December bill never
cleared. v8 re-files the payments already stored.

### Cycle state

`billAwaitsNextCycle` decides the headline: a bill that is **fully paid** and more than ten days
past its due date is history, and the card shows "New cycle — statement awaited" instead of the
settled amount. An unpaid bill is never hidden, however old.

### Legacy cleanup (v7)

Older builds minted a card from any 4-digit number. The repair never merges by issuer. It
re-reads the `messages.body` behind each row's bills and payments and moves a row only when **all**
of its same-issuer evidence names one other existing tail. A numberless row with no evidence is
left alone when the issuer has two or more cards with data, because nothing can attribute it —
that is the owner's two genuine ICICI cards (XX5005 Amazon Pay, XX2000 Coral). Rows holding no
bill and no payment are deleted last.

## 7. Entities (`lib/src/core/extract.dart`)

- **Codes**: OTP-ish codes with purpose and expiry, scam messages skipped. A code in the last ten
  minutes notifies (capped at three per sweep); live codes render at the top of the inbox with
  copy-to-clipboard.
- **Reminders**: `bill` / `travel` / `appointment`. Every branch is gated on evidence. A *bill*
  needs a bill noun plus a payable phrase; a *travel* reminder needs a carrier word **or a known
  booking brand** (IRCTC, RedBus, AbhiBus, MakeMyTrip, Goibibo, ixigo, Cleartrip, Yatra,
  EaseMyTrip, ConfirmTkt) plus a PNR or a parseable date; an *appointment* needs an appointment
  word and a future date. The travel branch is evaluated **before** appointment, because
  "booking confirmed" appears in both and used to turn bus tickets into appointments.
- **Deliveries**: courier, tracking id, status and ETA. Courier tables are compiled once, not per
  message.

Reminders are deduped by `fingerprint` so the same bill announced repeatedly moves one row
forward. `_resolvePaidReminders` closes a bill when a payment for it arrives.

## 8. UI

- **Shell** (`ui/shell.dart`): four destinations — Inbox, Money, Due, Settings — as a bottom bar
  on a phone and a rail on a wide screen. `AppShell(initialIndex:)` exists so the screenshot
  harness can open Settings at 1440 (the "settings" golden used to be an inbox screenshot).
- **Design system** (`ui/design.dart`): `Skin` (dark/light colour set) provided by `SkinScope`,
  `Aurora` (the two light sources), `Glass` (the panel), `Typo` (title/body/label/num/code/hero),
  `SectionHeader`, `FilterPill`, `RoundButton`, `StatTile`, `SpendChart` (gridlines + average rule
  + peak), `Hairline`, `RingProgress`, `EmptyState`. Screens compose these; they do not invent
  styles.
- **Formats** (`ui/format.dart`): `money()` (Indian grouping), `moneyCompact()` (lakh/crore above
  a lakh, used where a tile is narrow), `dayLabel()` ("25 Nov", "Today"), `titleCase()`,
  `kHiddenMoney` ("••••••").
- **Numbers can be hidden.** `AppState.numbersHidden` is true when the owner flipped the eye
  **or** the fingerprint lock is armed and this session is not unlocked. Every figure that matters
  goes through it, including card dues and account balances.
- **Every money row opens something**: Movements, "Where it went", "Top merchants", day rows and
  card repayments all lead to the source SMS; a row whose message is gone shows a sheet of the
  parsed fields instead of doing nothing.
- **Inbox**: rows keep their detail; tapping the avatar or sender name opens
  `SenderThreadScreen` (all messages from that address, oldest first, chat-style, marked read as
  you open them). Consecutive rows from one sender fold into a run (`groupRunsBySender`, a pure
  function). Back during selection cancels the selection (`PopScope`).

## 9. Native layer and the SMS role

Channels: `app.smsgrid/sms` (inbox read, drain, send, contacts, role, compose intent) and
`app.smsgrid/notifications` (alarm sync, cancel, notify now).

Android only offers an app in **Settings → Default apps → SMS app** when it declares all four
components, and the manifest has all four (verified in the built APK with `aapt2`):

| Component | Requirement |
| --- | --- |
| `MainActivity` | `ACTION_SENDTO` for `sms`, `smsto`, `mms`, `mmsto`, exported |
| `SmsDeliverReceiver` | `SMS_DELIVER`, `android:permission="android.permission.BROADCAST_SMS"` |
| `WapPushDeliverReceiver` | `WAP_PUSH_DELIVER` + `application/vnd.wap.mms-message`, `BROADCAST_WAP_PUSH` |
| `HeadlessSmsSendService` | `RESPOND_VIA_MESSAGE` with `SEND_RESPOND_VIA_MESSAGE` (not `SEND_SMS`) |

Requesting the role (`SmsRoles.requestRole`) tries, in order: `RoleManager.createRequestRoleIntent`
(Android 10+), the legacy `ACTION_CHANGE_DEFAULT` dialog (pre-10, and when the role is unavailable),
then `Settings.ACTION_MANAGE_DEFAULT_APPS_SETTINGS`. Each path returns a **code**
(`role_prompt`, `change_dialog`, `change_dialog_no_role`, `role_unavailable`,
`role_error:<Class>+settings`, …) that `core/role_outcome.dart` turns into a sentence, and
`SmsRoles.report()` returns the device's own verdict requirement by requirement plus the package
that answers the prompt.

The chooser returns before the user picks, so `MainActivity.onResume` tells Dart
`roleRequestReturned` once — that is the only way the app can distinguish "the sheet never
appeared" from "it appeared and was dismissed", and `returned:not_default` is what the settings
card shows.

MMS is **not** supported. The WAP push receiver exists only for eligibility and posts one
notification saying the picture message was not saved.

## 10. Privacy and permissions

Runtime permissions are asked for where they are used, never at launch:

- **SMS** (`READ_SMS`, `RECEIVE_SMS`, `SEND_SMS`, `WRITE_SMS`) — the inbox, and sending from the
  compose screen. `WRITE_SMS` is signature-level: writing to `content://sms` only works by being
  the default SMS app, and every write is best-effort.
- **Contacts** (`READ_CONTACTS`) — only when the recipient picker opens; used to show a name
  instead of a number. Never stored.
- **Notifications** — for reminders and alerts.
- **`USE_BIOMETRIC`** — only when the owner arms the fingerprint lock.
- **`SCHEDULE_EXACT_ALARM`** — can be revoked; the scheduler falls back to inexact.
- **`RECEIVE_BOOT_COMPLETED`** — re-arms alarms after a reboot.

No analytics, no network calls, backups disabled (`allowBackup=false`, extraction rules), and the
database is excluded from cloud backup. `READ_CONTACTS` was once removed for being unused and came
back with the contact picker — do not declare a permission without a code path that reads it.

## 11. Invariants worth protecting

1. One message row per physical SMS (`external_id`), however many times the inbox is swept.
2. One bill per `(card, cycle)`; one repayment per `(card, amount, day)`.
3. A card cycle key is the **due month**, not the payment month.
4. `rankTier` and `rankSql` must agree, and the clock is bound six times.
5. Spending ≠ money out: card payments, loan instalments and transfers are not spending.
6. A limit is not a balance, and a balance is not a spend.
7. Every figure honours `numbersHidden`.
8. A message the app cannot explain is stored and shown as a message — never dropped.
