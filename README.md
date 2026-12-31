# SMSGrid

An open-source Android SMS organizer. It reads your texts, ranks them by what needs you, lifts
one-time codes out with a live countdown, builds a passbook from bank messages, and turns bills,
tickets and parcels into reminders that actually notify you.

Everything runs on the phone. There is no account, no server, no analytics, and no `INTERNET`
permission in the shipped APK.

**Working on the code?** Start with [`AGENTS.md`](AGENTS.md) (rules, commands, traps),
[`docs/DESIGN.md`](docs/DESIGN.md) (architecture, schema, the money and card models) and
[`docs/HANDOFF.md`](docs/HANDOFF.md) (current state, known limits, how to handle the next bug
report). Those three are written to be enough for someone — or something — picking this up cold.

## Why there is no on-device model

Considered and rejected, on arithmetic rather than taste.

At 4-bit quantisation a model needs about half a byte per parameter, so a 100 MB
budget buys roughly 135M parameters — and that is before the native runtime
(15–25 MB per ABI) and a tokenizer, in an app whose Flutter engine alone is 54 MB.
The models that fit at that size cannot reliably turn *"INR 700.00 spent using
ICICI Bank Card XX5005 on 09-Dec-26. Avl Limit: INR 1,16,125.69"* into a structured
amount-versus-limit decision. Getting that wrong is worse than not having it: the
failure mode is a wrong rupee figure the owner cannot see is wrong.

The alternative — a deterministic parser, with every real message the owner has
sent pinned as a test — is what the app does instead. `test/cards_test.dart` and
`test/bank_test.dart` exist precisely so a wrong reading is caught here rather than
discovered in a ledger later.

If a model is ever added it should run as an *assistant* that proposes a parse for
messages the rules cannot handle, with the rule result shown alongside it — never
as the thing the numbers come from.

## What changed in 1.32.0

- **A warm goodbye when a journey departs.** When the live departure countdown reaches zero, the
  Inbox replaces the ticket with a **“Hope you had a pleasant journey!”** card: a tick mark draws
  itself in a circle, then the wish fades and slides in, followed by the train/bus and route.
- Opening the app within 48 hours of departure shows the same card once; it can be dismissed and
  stays dismissed for that trip. Journeys older than 48 hours get no card.

## What changed in 1.31.0

- **Travel card time-left tile.** The Inbox journey card's facts panel no longer leaves
  its right third empty: a dedicated tile shows **TIME LEFT · N DAYS LEFT** for future
  journeys, and switches to a live **DEPARTS IN · HH:MM:SS · LIVE** countdown once
  departure day arrives (recalculated from the wall clock every second).
- The facts grid now measures inside its padding, so the left fact columns no longer wrap
  early and leave the right side blank. Applies to train, RedBus/AbhiBus bus and other
  travel reminders that use the same banner.

## What changed in 1.30.0

- **PNR Status confirmation now knows your operator and plan.** Instead of the blanket
  “This may cause charges on your mobile account.”, the dialog reads the carrier messages
  on the phone (Jio, Airtel or Vi), matches the active plan against a bundled offline
  catalog of every fetched prepaid plan, and shows either:
  - **Free SMS within India** in green, naming the plan and allowance — for example
    “You have Jio and your current plan supports free SMS within India.” with
    **Jio ₹3599 · 365 days · 2.5 GB/day** and **Includes 100 free SMS per day within India**; or
  - **Standard SMS charges apply.** in amber when the operator/plan is unknown, the plan
    has no included SMS, the recharge is expired, or only an add-on/top-up was found.
- **Offline plan catalog** (`assets/plans.json`): 318 unique prepaid plans fetched from the
  operators' official listings — 136 Jio, 57 Airtel and 125 Vi (Tamil Nadu circle for
  circle-specific packs) — with price, validity, data, voice, SMS allowance and base-plan
  flag. Nothing is fetched at runtime.
- **Plan detection order:** latest successful base-plan recharge SMS (add-on data packs and
  top-ups are skipped; expired recharges are ignored) → operator plan-expiry reminder →
  daily data-quota alerts only when every matching base plan agrees on the SMS allowance
  → carrier-only fallback. A plan with a total SMS bundle is described as a total, not per
  day; a plan with no outgoing SMS shows standard charges.
- **“Remember my choice” is tied to the exact plan/free-SMS state**, so a remembered tap
  cannot hide a later charge after the plan changes. On dual-SIM phones with plan messages
  from two operators the dialog adds a default-SIM caution, and the 139 SMS now follows the
  app's default SIM setting.
- **Not verified on a physical device** (no device/emulator here): verified by unit/widget
  tests, real-SQLite store test, golden renders, `flutter analyze`, Kotlin unit tests and
  the signed APK audit.

## What changed in 1.29.1

- **Status line beside PNR Status now follows the latest 139 reply.** The trip card
  and Inbox journey card showed “Booking status: WL 65” under a Confirmed/S5/47
  header because the original booking status was printed there. It now reads
  **“Current status: Confirmed”** (or RAC / WL n when that is what the reply says),
  falling back to Booking status only when no current status was parsed.

## What changed in 1.29.0

- **PNR Status button on train cards** (Tracker trip card and the Inbox journey
  banner), matching SMS Organizer: sends `PNR <number>` to 139 after a confirmation
  (the system confirmation still appears when SMSGrid is not the default SMS app;
  the default-app dialog has “Remember my choice”), and shows **Booking status** and
  **Status last checked on <date>**.
- **Chart-preparation and 139 PNR replies update the existing trip in place**: the
  same PNR row gains `Current Status` (CNF/S5/47/SL → Confirmed · Coach S5 · Seat 47),
  `Chart Prepared`, train/class/route/boarding details, and the Inbox journey card
  updates its STATUS / COACH / SEAT / CHART tiles immediately. The trip is not
  duplicated and View SMS still opens the original booking message.
- **Parser additions:** `Journey Dt`, `BoardingStn`, `ReservedUpTo`,
  `Booking Status : GNWL/65/GN`, `Current Status : CNF/S5/47/SL`, and a fallback
  status update by PNR even when a 139 reply carries no journey date.
- **Schema v22:** `reminders.booking_status` and `reminders.pnr_checked_at`.

## What changed in 1.28.1

- **OTP notifications now look like SMS Organizer's card:** the code is shown huge
  (`44sp` expanded / `26sp` collapsed) with “OTP from SENDER”, plus **Copy** and
  **Delete** actions. Delete removes that SMS from SMSGrid and, when SMSGrid is the
  default SMS app, from the phone inbox; everything else stays in the inbox.
- **Fixed OTP detection for “438300 is One-Time Password for …”** (no “your/the”
  before the phrase). Native detection now matches the Dart extractor's wording so
  these messages get the OTP card instead of the normal message notification.

## What changed in 1.28.0

A large parity pass against Microsoft SMS Organizer, built offline-first:

- **Notification fixes:** muted and blocked senders no longer alert (suppressed before
  Dart runs), OTPs get their own channel with Copy / Mark read and the expiry the SMS
  actually prints, and the notification settings are per-type (codes, reminders,
  backup, lock-screen content privacy). Message cards now have an inline **Reply**
  action with the owner's quick replies as choices; replies go through the shared
  sender and are saved to Sent and the local conversation.
- **Inbox:** Unread and Blocked filter pills, Mark all read menu, pinned conversations
  strip, pin/rename/hide conversation, call and add/view contact, mark unread, bulk
  move to category and bulk share. Threads have a Select mode (Copy/Share/Forward/
  Star/Hide) while long-press copy still works. Message detail adds a metadata card
  (time, SIM, direction, delivery status), Share/Forward/Add reminder/Mark unread.
- **Compose:** message signature, quick-reply chips, dual-SIM picker (asks Phone
  permission only when tapped), voice typing via the system recogniser, scheduled SMS
  with alarms, draft persistence, share-to-SMSGrid (`ACTION_SEND` text) and delivery
  reports (Sent / Delivered / Failed) shown in message detail.
- **Reminders & Tracker:** custom reminder notes, Add reminder from any SMS (source
  attached), richer notification bodies (amount, coach/seat, route, notes), parcel
  details (item, COD, agent call, Track link, dismiss with Undo), share trip and open
  PNR status in the browser while copying PNR.
- **Money:** card total limit / outstanding / utilisation parsed from card SMS and
  shown on card detail; investment orders (SIP, mutual fund, stock buy/redeem with
  units/NAV) parsed and listed under Money → Money moved → Investments.
- **New screens:** Offers & coupon codes (on-device from promotional SMS, category
  filters, copy code, expiry, open link), Quick replies manager, Scheduled messages,
  Storage & cleanup (opt-in local hide of old OTPs/promotions/blocked with Undo),
  About & privacy, and an Investments view.
- **Backup:** opt-in automatic weekly encrypted backup to `Downloads/SMSGrid` with the
  passphrase held in Android Keystore (manual backups still never store it); restore
  remains a manual file choice.
- **Appearance & delivery health:** 24-hour time, in-app text size, battery-optimisation
  status/request and autostart/app-info shortcuts, launcher shortcuts (New message,
  Reminders, Latest chat), and Android channel settings link.
- **Schema v21** adds conversation pinned/display names, parcel detail columns,
  card limit columns, `scheduled_sms` and `investments`. Backups carry the new tables
  and settings.

Not included in 1.28.0: MMS, cloud/account sync, online-only features (web offers,
live train/flight feeds, weather/cricket/exam cards, cloud translation — external
browser links are used instead), and full UI localisation. The APK still ships with no
`INTERNET` permission.

## What changed in 1.27.1

- **Unread count moved up into the header caption; the counter banner is
  gone.** The separate two-tile strip (`4,682 unread` / `12,576 on device`)
  under the header is removed. The caption under `Inbox` now reads
  **`12,576 messages · 4,682 unread`** (Indian digit grouping, unread shown
  only when there is at least one unread message). That gives the journey
  ticket and messages another ~70 px of height on a phone and keeps both
  numbers in one quiet line instead of a whole band.

## What changed in 1.27.0

- **Inbox redesign: the journey card is a structured itinerary instead of a
  run-on paragraph.** Header row: transport badge, `IRCTC · PNR …` title and the
  `View SMS →` pill. Itinerary row: `9:50 PM` with `TOMORROW` and the date in
  its own column, a hairline divider, then `Thanjavur → Chennai Egmore` in
  display type (train name underneath when the SMS gives one). Ticket facts sit
  in a tinted grid of labelled tiles: `STATUS`, `CLASS`, `COACH`, `SEAT`,
  `BERTH`, `BOARDING`, `TRAIN`, `CHART`, three per row on phones and four on the
  wide rail; long station names shrink to fit. Every detail the old banner
  showed is kept — nothing was dropped for looks. `View all N trips & bookings`
  is a full-width tinted action under the card.
- **The journey card and the Jio strip now scroll with the message list.**
  Previously the journey card and counters were pinned above the list while
  the Jio strip scrolled inside it, so a phone spent most of its first screen
  on cards before the first SMS. Now only the header, counters and filter row
  are fixed; the journey ticket and Jio card lead the scroll (and still hide in
  selection mode).
- **Counters are two matched tiles** with icon badges and Indian digit grouping
  (`4,682 unread`, `12,574 on device`), instead of one wide slab; filter pill
  counts use the same grouping, and the filter row fades its right edge so
  chips scroll off cleanly rather than being sliced mid-word.
- **Jio daily data card is stacked and aligned:** icon badge + `JIO DAILY DATA`
  + quota pill header; the headline (`50% used` / `No alert today`) sits above
  the full-width usage detail; chevron in its own gutter; rounded progress bar.
- **Message rows refined:** unread sender and preview are stronger, timestamps
  use tabular numerals, the chip row wraps inside its own column so busy hints
  can never push the amount off the right edge, and date headings carry a
  fading hairline. On the wide desktop rail timestamps now sit at the right
  edge instead of drifting to the middle.
- **Verified:** `flutter analyze` clean; **1028 Flutter tests passed** (new
  `test/inbox_layout_test.dart`: digit grouping, fact-grid labels and route,
  the journey card scrolling away with the list, grouped counters). Goldens
  regenerated and opened for phone, desktop, desktop light, grouped and
  selection. Kotlin untouched (Dart-only change).

## What changed in 1.26.2

- **The station map now covers every real code in the dataset, not 10,384 of
  them.** The previous build's generator dropped rows whose dataset name was
  just the code in capitals, which silently lost **346 real stations** —
  including Okha, Bhuj, Beas, Puri, Rewa, Durg, Sion, Diva, Vapi, Ajni,
  Barh and Ara, plus the one-letter codes **R (Raipur Junction), G (Gondia
  Junction), J (Jalna), S (Shrirangapatna), Y (Yeliyur), D (Deula), F
  (Divine Nagar Halt), H (Venkatagiri Kote Halt)**. All are back, bringing the
  bundled map to **10,730 codes** from the same CC0/MIT source (only XX-/YY-
  placeholder, nameless and XXX rows excluded).
- **Compact IRCTC routes with one-letter codes parse now** (`R-BSP` → Raipur
  Junction → Bilaspur Jn), and `Boarding at R only` resolves to Raipur
  Junction instead of the raw code or `R ONLY`.
- No schema change: the map and parser are read live, so codes already stored
  in travel reminders render with names immediately after installing.
- Verified: `flutter analyze` clean, **1024 Flutter tests passed**, Kotlin
  unit tests green, release APK signed v1+v2+v3.

## What changed in 1.26.1

- **Compact IRCTC booking SMS now yields class, coach, seat, route and
  boarding point.** IRCTC's short format
  `PNR:5013063932,TRN:16866,DOJ:29-12-26,SL,TJ-MS,DP:21:50,Boarding at TJ only,`
  `SRI ARAVINDAN V,S4 1,Fare:345,...` has no `Cls:`/`Coach:`/`Seat:` labels, so
  the previous parser read only the PNR, train, date and boarding point. It now
  reads the bare class token (`Class SL`), route token (`TJ-MS`), coach/seat
  pair (`Coach S4`, `Seat 1`) and boarding station from that line.
- **RAILWAY STATION CODES SHOW AS REAL PLACE NAMES.** Every station code is
  bundled offline (DataMeet Railways CC0 + IamYVJ MIT via the India Railway
  Station Directory, fetched 2026-12-06; 10,730 codes as of 1.26.2).
  `TJ` now reads **Thanjavur**, `MS` **Chennai Egmore**, `TBM` **Tambaram**,
  `SBC` **Bangalore City Jn**, `NDLS` **New Delhi** — on the inbox banner,
  board row, Tracker chips and Ticket details card, for both station codes and
  boarding point. Unknown codes fall back to the code instead of going blank.
- **Existing stored tickets are re-read once.** Schema v20 triggers the travel
  backfill again so the PNR already on the phone gains its class, coach/seat
  and station names on upgrade without re-importing.
- **Copy any message from a sender's full conversation.** Opening a sender's
  profile/all-messages screen now puts a copy icon on every bubble, and a
  long-press on a bubble copies its text too, with a "Message copied"
  confirmation. Before this the bubbles on that screen were plain text, so the
  only copy route was opening each message's detail; both the copy button and
  long-press make copying direct without leaving the conversation.

## What changed in 1.26.0

- **IRCTC ticket details are read and shown explicitly — class, coach, seat and
  boarding point can no longer be mistaken for each other.** The IRCTC chart SMS
  (`PNR-… / Trn / Dt / Dep.Time / Frm–To / Cls / P1-B5,11 / Boarding allowed
  from … only / Chart Prepared`) and the booking-confirmation style SMS are now
  parsed for every detail they carry: ticket status (Confirmed / RAC / WL n),
  class (`Class 3A`), coach (`Coach B5`), seat (`Seat 11`), berth (`Lower`),
  boarding point (`Board TJ`), train number and name (`Train 22676 KARNATAKA
  EXP`), route (`TJ → TBM`), departure time and chart status (`Chart Prepared`).
- **Every surface shows them.** The inbox journey banner and its "View all"
  board row carry a labelled detail line; each Tracker trip card shows labelled
  chips (so `S1`, `A3`, `B2` are always marked **Coach**); the reminder list
  badge says `Coach B5` / `Seat 11` on separate lines; and opening the SMS shows
  a structured **Ticket details** card with PNR, train, class, coach, seat,
  berth, boarding point, route, departs, ticket status and chart status.
- **Existing tickets are repaired on upgrade.** Schema v19 stores the new
  fields (`boarding_point`, `chart_status`, `berth`, `train_name`,
  `ticket_status`) and re-reads every stored travel reminder from its source SMS
  once, so journeys already on the phone gain their boarding point and other
  details without re-importing anything. Restores run the same refresh.

## What changed in 1.25.0

- **Alerts are now posted the instant the SMS lands — in Kotlin, from the
  receiver itself.** The notification used to wait for a headless Flutter
  engine to parse the message; when Android froze that background work the
  fallback fired only after the 15–20 s timeout, so SMSGrid sat 30–40 s behind
  other apps. `SmsReceiver`/`SmsDeliverReceiver` now call
  `Notifier.notifyArrival()` in `onReceive`: conversation card, "Mark as read",
  and — when the text carries a one-time code — "Copy code" with an expiry,
  detected by a conservative native `OtpQuick` regex.
- **No duplicate alerts from Dart:** the background engine now only parses,
  stores, updates the OTP widget and re-arms reminder alarms; `_notifyArrivals`
  and the 20-second raw fallback were removed, and the engine holds a short
  partial wake lock so the background parse finishes instead of being frozen.
- **Silencing the old SMS app is one tap away.** Android delivers
  `SMS_RECEIVED` to every app with SMS permission even when SMSGrid is the
  default, so Microsoft SMS Organizer can still post its own alert. When
  SMSGrid is the default, **Settings → Messages** now lists the other
  SMS-capable apps that still hold that permission and offers **"Turn off alerts"**, which opens that app's system notification settings
  directly. (An app cannot switch off another app's notifications itself.)

## What changed in 1.24.1

- **Message detail → all messages from that sender.** The full-message view now
  has a **"View all from <sender>"** row directly under the message (with the
  conversation's message count) and the same entry in the ••• menu. Either opens
  that sender's complete conversation — reachable from the inbox, search, a
  Tracker/booking card, or anywhere a message is opened.

## What changed in 1.24.0

- **Every trip and booking is reachable.** The inbox banner shows the nearest
  journey with its one-tap View SMS and, whenever anything else exists — a
  second trip, or any booking — an explicit **"View all N trips & bookings"**
  row. It opens a board listing every upcoming journey and every booking, each
  with its own **View SMS** and **Open link**. The old "+N more" was a dead end;
  with only bookings and no trip, the banner shows a Bookings card instead.
- **BookMyShow, RedBus, District, TicketNew, IRCTC UTS and other travel apps**
  are now parsed from SMS into booking cards (`lib/src/core/bookings.dart`,
  verified against the owner's backup texts): brand, booking/order/reference id,
  route or venue (RedBus "Chennai → Thanjavur", District/TicketNew food orders),
  link, and an event date when the SMS states one. OTPs, wallet promos,
  cancellations and balance alerts are ignored.
- **Schema v18 — `bookings` table**, derived from messages like reminders:
  duplicates fold by brand + reference (BookMyShow texts the same booking from
  two short codes), hiding the source SMS hides the card, and the v17→v18
  upgrade (and a backup restore) backfills bookings from messages already
  stored — the owner's old booking SMS surface without re-importing.
- **Dated bookings become travel reminders** with the same departure alarm as
  an IRCTC ticket (title `BookMyShow · Booking ID …`); undated ones stay cards.
- **Tracker → Trips** gains a **BOOKINGS & OUTINGS** section: every booking
  card has View SMS, Open link and **Remind me** (In 1 hour / 3 hours / tomorrow
  9 AM / in 3 days 9 AM), which creates a real alarm-backed reminder in the
  normal reminder store. The Trips pill and caption count journeys + bookings.

## What changed in 1.23.0

Audited against **Fossify Messages** (the maintained open-source SMS app);
the full comparison is in `docs/ROBUSTNESS-AUDIT-1.23.0.md`.

- **Notification "Mark as read"** on every message card (Fossify parity): marks
  the sender's unread rows read in SQLite, cancels only that card, clears the
  bundled conversation history and tells the running app to refresh — no need
  to open the app to clear a message you already read in the shade. Swiping a
  card away now forgets its history; reading or hiding a message in the app
  cancels its card.
- **Notification ids are namespaced** (reminders `0x1…`, OTP alerts `0x2…`,
  message conversations `0x3…`): a code row id and a reminder row id can no
  longer overwrite each other's notification, and neither can collide with a
  conversation hash.
- **Native actions reach the live UI**: reminder Done/Snooze and message
  Mark-as-read broadcast a package-scoped data-changed signal; the foreground
  activity forwards it to Dart, which bumps `dataVersion` and reloads kept-alive
  tabs (and refreshes them on returning to the foreground too). **Stored alarms
  now keep `sender` and `code`**, closing a gap where a re-armed alert lost
  where it came from. Boot receiver also re-arms on `TIME_SET` and
  `TIMEZONE_CHANGED` like Fossify.
- **Database:** `PRAGMA busy_timeout = 5000` on every connection (foreground,
  background-ingest engine) and 3000 ms on raw receiver handles, so concurrent
  writers wait instead of failing with `SQLITE_BUSY`. Schema v17 adds
  `idx_messages_live_order (deleted, blocked, received_at DESC, id DESC)`: the
  inbox's first page now streams from the index instead of sorting every live
  message in a temp B-tree. Restore/erase also clear stale shade cards.

## What changed in 1.22.3

- **Money and Tracker open instantly after a full app close.** The last-rendered
  views are persisted as JSON snapshots in the settings table (`ui_cache_v1:`),
  parsed at boot, and used to paint the tab on its first frame — then the screen
  verifies against the database silently and rewrites the snapshot. No spinner
  on a cold start when the app has been opened before. Money keeps one snapshot
  per range (7/30/90/all), so switching back to a visited range is instant too;
  Tracker's cached Safe-to-Spend recomputes today's "days till payday" from the
  cached payday and balance, and a snapshot whose payday has passed is ignored.
  A corrupt snapshot is skipped (the tab loads normally).
- **The cache can't go stale or survive a wipe:** restore, erase, demo
  add/remove, and re-sort clear snapshots and bump `dataVersion`; every sync
  bump (new rows, retired rows, settled delivery reminders, spawned recurring
  reminders) makes kept-alive tabs reload and rewrite their snapshots. Saves are
  serialized per key, stale in-flight loads are discarded by version, and a
  wipe bumps an epoch so a queued write can't resurrect old data. Snapshots are
  never exported in backups (`kBackupSettingKeys` only).

## What changed in 1.22.2

- **A full sweep imports the newest 3,000 messages only — never the deep
  history.** Paging made the sweep walk the entire mailbox, which on a phone
  that has texted for years meant thousands of slow inserts of old SMS against
  the live UI: Money and Tracker sat on their spinners and opening an SMS
  waited seconds. `kFullSweepMaxMessages` caps the sweep window; a sweep that
  reads its window stamps itself (the 24-hour throttle finally holds), and only
  an inbox that fits inside the window is reconciled.
- **Opening a message is immediate.** The tap no longer awaits the `markRead`
  database write before navigating; read-marking and the count refresh run in
  the background.
- The 1.22.1 fixes remain: launch/resume run only the incremental sweep, a due
  full sweep is deferred and batched, and visited tabs stay alive with silent
  in-place refresh.

## What changed in 1.22.1

- **Tabs no longer sit on a spinner — launch and tab switching are instant.**
  The first full sweep on a mailbox larger than the old 3,000-message cap
  imported all the previously unseen older messages in one database
  transaction; every screen's read queued behind it (Money and Tracker spun),
  and closing the app rolled the sweep back so it started over next launch.
  Launch and resume now run the incremental sweep only — a due full sweep is
  deferred 8 seconds — and the sweep's imports are batched into short
  100-record transactions that commit progress and yield between batches.
  Already-known rows are skipped in memory, and the sent-copy lookup is skipped
  entirely when the database has no locally sent rows to adopt.
- **Opened tabs stay alive.** The shell keeps each visited tab mounted
  (`IndexedStack`), so returning to Money, Tracker or Settings never remounts
  the screen or re-runs its queries behind a spinner; new imports refresh the
  visible tab silently in place (`dataVersion`). Money also stops loading and
  reports the error if a read ever fails instead of spinning forever.
- Kotlin role-request test runs on the same Robolectric SDK (35) as the rest of
  the suite, so CI does not download an extra Android image.

## What changed in 1.22.0

- **"Set as default SMS app" now opens Android's real SMS chooser.** The role
  intent was started with plain `startActivity`; AOSP's `RequestRoleActivity`
  reads the requesting package via `getCallingPackage()`, which is null unless
  the activity is waiting for a result, so the system screen closed itself
  immediately and nothing appeared. It is now started with
  `startActivityForResult` (the same pattern Fossify Messages / Simple SMS use),
  the result is reported back through `roleRequestReturned`, and the Settings
  button goes straight to the Android dialog (the MMS warning is already shown
  above it). Covered by Robolectric tests that fail against the old call.
- **Fast launches instead of seconds of loading every time.** The once-a-day
  full inbox sweep could never finish when the inbox held more than 3,000
  messages: the single read was capped, `length < limit` was never true, the
  sweep never stamped itself, and so every launch and resume re-read and
  re-checked thousands of SMS (blocking the inbox's first queries behind one
  long transaction). The sweep now pages through the whole folder with a
  `(date, _id)` keyset cursor, stamps itself when complete, and `ingestMany`
  preloads existing external ids in batches instead of one query per message.
  Sync no longer blocks the first frame, boot loads all preferences in one
  query and marks the shell ready before biometric/role checks, the splash
  uses the new logo mark, and the rules re-sort runs after the first frame.

## What changed in 1.21.0

- **New launcher icon — the Grid Bubble.** The app icon is now logo #1: a teal chat
  bubble holding a 2×2 grid, one tile lit. The adaptive foreground ships at every density
  (`mipmap-*/ic_launcher_foreground.png`), the background is the logo's navy gradient with
  the teal glow, Android 13+ themed icons get a single-colour `ic_launcher_monochrome`
  mask, and legacy launchers get regenerated `ic_launcher.png` tiles. `tool/make_icon.py`
  redraws every resource from the same shapes; the preview sheet is in
  `/home/ubuntu/projects/smsgrid-logos/icon-1-adaptive-preview.png`.
- **Notification taps open that exact SMS.** Tapping a message notification while the app
  is open or cold-starting opens the message it announced (matching sender + timestamp,
  within a 5-minute window for OTP alerts), marks it read, and falls back to that sender's
  conversation if the SMS is not in the local database. Per-sender PendingIntent request
  codes stop one conversation's tap intent from overwriting another's. OTP code alerts carry
  the sender and time their SMS arrived.

## What changed in 1.17.0

**All contacts with an A–Z fast rail, a scrolling Jio strip, neon accents and
high-refresh-rate scrolling.**

- **All 3,000+ contacts load.** The picker was capped at 30 by the bridge's
  default `limit: 30` and the native `searchContacts` loop — only the first 30
  ever came back when the search box was empty. The picker now asks for the whole
  phonebook (`limit: 0`, native treats `<= 0` as unlimited), filters locally as
  you type (names, raw numbers and pure-digit queries — a query with letters no
  longer matches random phone numbers), sorts A–Z with `#` last, and shows the
  count (`3,214 contacts`, or `12 of 3,214` while searching).
- **A–Z rail on the right.** Only the letters present are shown; tap or slide
  down the rail to jump to the first contact for that letter, with a small neon
  letter bubble while sliding. Rows are fixed-height (`itemExtent: 58`) and built
  lazily so thousands of contacts scroll smoothly.
- **Jio banner scrolls with the inbox.** The strip moved from the pinned header
  column into the inbox list as its leading item, so it scrolls away with the
  messages instead of staying fixed on top.
- **Neon accents for Jio and sending.** The Jio strip/sheet use a cyan–violet–
  pink neon border, glowing progress bar and note colours; the bottom **+**, the
  compose icon/Send button, the conversation composer's top line and send
  button, and outgoing “You” bubbles use the same neon treatment.
- **120 Hz scrolling.** `MainActivity` asks Android for the display mode with the
  highest refresh rate (`preferredDisplayModeId` + `preferredRefreshRate`) on
  create, so phones with 90/120 Hz panels run the app above 60 Hz; devices with
  only 60 Hz keep their default. (Native build verified; a physical 120 Hz panel
  is not available on this machine to measure.)
- Tests: new `contact_picker_test.dart` (46 contacts not truncated at 30, C-rail
  jump, name and number search, bucket sorting) and a Jio scroll test; all tests
  green UTC and Asia/Kolkata.

## What changed in 1.16.0

**A plus button at the bottom, sent messages that actually show, and a message box
inside every conversation.**

- **Bottom-bar compose button.** The phone bottom bar now has a raised circular
  **+** between Money and Due (`New message` tooltip). It opens the same compose
  screen as the Inbox header action.
- **Sent messages appear at once.** Android's copy to `content://sms/sent` is
  best-effort and is not read until the next sync, so a sent SMS used to vanish
  from the app. The compose path now records the outgoing row locally with
  `external_id = local_sent_<micros>` and bumps the inbox data version; the
  message shows immediately as the newest inbox row and as a right-aligned "You"
  bubble in the conversation. When the device's `sent_<id>` copy later arrives
  from the sent folder, `Store.ingestMany()` folds it into the local row
  (same recipient thread, body, within five minutes) instead of duplicating it.
- **Message box inside a conversation.** Every sender screen (`SenderThreadScreen`)
  now has a composer at the bottom: type a message and tap the send icon (or use
  the keyboard Send action). It requests SMS permission, sends through the same
  bridge as compose, stores the sent copy locally, clears the draft, reloads the
  thread and lands on the new bubble. Failures stay inline above the box without
  losing the text. The header's compose button also reloads the thread after a
  successful send.
- **Empty state** padding eased from 32 to 24 so the empty-inbox text cannot
  overflow by a pixel at short heights.
- Tests: `test/send_flow_test.dart` covers local sent storage, sent-folder
  folding (no duplicate), the in-thread message box, compose-screen storage for
  inbox/thread, and the bottom plus button.

## What changed in 1.15.0

**Smart order removed, and a small Jio daily-data space added to the inbox.**

- **Smart order is gone.** The inbox no longer has a sort-toggle button or a
  Settings → Ordering choice; it is always newest-first, grouped by calendar
  day. The tier ranking, `rank_tier` recomputation, `SortMode` preference and the
  "need you today" counter were removed. Consecutive messages from one sender
  still fold into a sender group, and starred/pinned flags still exist in the
  data model.
- **Jio daily data strip** at the top of the inbox (only when Jio daily-usage
  SMS are on the phone). It reads the actual JioPay messages — English and Tamil,
  all four quota wordings (`Daily Quota`, `Daily Data Quota`, `Daily quota as per
  plan`, `தினசரி … ஒதுக்கீடு/கோட்டா`, `திட்டத்தின் படி டேட்டா`) — and shows the plan's
  daily quota (2.5 GB on the owner's plan; 1.5 GB, 2 GB or anything else printed in
  the SMS works too). The progress bar follows the percentage the latest alert
  states: 50% → half, 80% → 80%, 100% → full and red with the 64 Kbps speed
  notice. With no alert yet today the bar is empty at the daily reset and names
  the last alert. Tapping the strip opens a small sheet with today's reading and
  the last 14 days' history (newest alert per day, quota and GB used). Total-data
  pack alerts ("Total Data Quota: 10.00 GB") are deliberately not treated as
  daily quota. Parsed from 336 daily alerts out of 353 JioPay messages in the
  owner's export (the other 17 are recharges, plan-expiry notices and six
  total-data alerts).

## What changed in 1.14.0

**Full-corpus accuracy audit against the owner's 3,267 imported messages.**

- **Indian Bank is Indian Bank, not IndusInd.** `INDBNK` was still labelled
  "IndusInd Bank" in the shipped sender table, so the reason line on every
  Indian Bank message and the classification screen named a bank the owner does
  not have. The table now says Indian Bank, and the About/evidence line agrees
  with the bank on the account row.
- **Categories re-derived from the whole corpus.** Every `-P` DLT header is a
  promotion (358 messages) instead of a transaction or personal depending on
  which offer words it happened to contain. JioPay data-usage alerts and BSNL
  service notices are account notices, not spam. Courier "To DELIVER … share
  OTP" messages are orders, not phishing; Gate margin alerts are account
  notices; URL alone no longer marks a genuine service SMS as spam.
  Result: spam dropped from 251 to 2 (the two real KYC smishing messages),
  transactions 2,228, promotions 385, orders 88, personal 564.
- **Money parsing fixes found by comparing every message to its ledger row:**
  slice amounts with a zero-width joiner (`Rs. 2,‌000` was stored as ₹2 on 21
  messages) now keep the full thousands; a BPCL fuel purchase is ₹1,000, not the
  ₹108.12 per-litre rate; cooling-period notices and revoked UPI mandates no
  longer become debits; card reversals are refunds; slice Store/Emergency-fund →
  savings pocket moves are internal transfers, not spending; card purchases at
  an unknown shop are no longer filed as transfers. The ledger went from 1,358
  to 1,355 rows, with every transaction amount matching its message.
- **Reminder fixes:** BSNL bills that write "bill of 470.80/-" without a rupee
  sign keep their amount, and BSNL reminders show ₹471/₹458 instead of a blank
  amount.
- **Upgrades repair the existing phone database.** Schema v16 re-derives stored
  non-manual transactions from their SMS and rebuilds pending automatic
  reminders once on upgrade; a rules-revision marker re-runs classification on
  stored messages (owner-corrected rows are left alone). Restoring an old backup
  runs the same repair, so restore and fresh ingest agree on every Money figure.

## What changed in 1.13.0

**Money and Due, rearranged around what a person actually asks.**

- **Money** now opens with **what you have** — total across all bank accounts,
  with the three largest balances shown and the rest behind "Show all N
  accounts" — then **Cards** (total owed, only the two largest on a phone, all
  in the right-hand column on wide screens), then **Spending** with its time
  range, chart, categories and merchants. The old huge red `NET CASH FLOW` hero
  is gone; money in/out, card payments and loan instalments live in a quieter
  "Money moved" card with the net figure as a secondary fact. Only the eight
  newest movements are drawn, with "View all" for the rest.
- **Due** opens with a summary card: **Still to pay** total, bill/ticket counts
  and an overdue badge with the overdue amount that jumps straight to the
  Overdue strip. Each bill row shows its title on the left and the amount on
  the right, with the due date below. IRCTC rows show the departure time, train,
  class and route with a highlighted **Seat 11 / S11** badge.

## What changed in 1.12.0

**Corpus-driven parser overhaul** (measured against the owner's full 3,267-message export):

- **IRCTC tickets have seats and the right time.** Chart-prepared IRCTC messages
  now parse PNR, train number, coach, seat/berth, class, from/to stations and
  departure time. `P1-B5,11`, `P1-RC,B5,47`, `P1-D3,18`, `P1-S11,31` all yield the
  seat. Dates/times are interpreted as IST (UTC+5:30), so a 13:00 train displays
  at 1:00 PM instead of 6:30 PM. The Due card shows `departs 4 Dec 2026, 1:00 PM ·
  Coach B5 · Seat 11 · No. 22676 · 3A · TJ → TBM`, and the Inbox travel banner
  shows the IST time and seat too.
- **No fake travel reminders.** Cancellations, insurance-premium notices, parcel
  updates, RailOne password changes, food-menu messages, RWallet debits and
  redBus card spends no longer become journeys. Travel dedupe is by PNR/train,
  never a three-day window, so two unrelated trips stay two reminders.
- **Bills are deduped and dated correctly.** Issuers are recognised by name
  (ICICI Bank, HDFC Bank, IDFC FIRST Bank, SLICE, BSNL, Ind Money, ...), so
  relayer SMS from CRED/Kotak fold into one reminder instead of three. The due
  date is read next to the due phrase (a BSNL invoice dated 03/06 due 19/06 is
  due 19/06, not 03/06), "today is the last day" resolves to end of today IST,
  and promotional "bill due soon" ads, refund alerts and discount ads are not
  bills.
- **Failed and declined money never counts.** "did not go through", "was
  declined due to insufficient credit limit" and failed debit alerts no longer
  create transactions/card payments. Failed transfers whose refund *was
  credited* still record the refund.
- **Deliveries fixed.** India Post S10 tracking IDs (`AM003433221IN`) are
  extracted, a successful delivery attempt marks the parcel delivered, and a
  Swiggy food-order delivery code is not turned into a parcel.
- **OTP noise removed.** Digits inside alphanumeric references (`CIB091036`) and
  promo codes (`TRFWXLCUQR3107`) are no longer copied as OTPs.
- **Bank labels fixed.** `INDBNK` is Indian Bank (not IndusInd), and SBM/Indian
  Bank/other body-only senders are named from message text.

## What changed in 1.11.0

**SMS export and import.** Settings → **Export & import messages** writes every
SMS (inbox and sent) as either:

- **JSON (restorable)** — full fidelity: sender, full text, timestamp, direction,
  read, starred, SIM and category. Import it on any phone running SMSGrid.
- **CSV (spreadsheet)** — the same messages with RFC 4180 quoting; opens in Excel
  or Sheets and imports back into the app.

Import accepts SMSGrid JSON/CSV and **SMS Backup & Restore XML** (`<sms
address date type body read .../>` with XML entities). Before writing anything
it shows a preview: file format, new vs already-here counts, inbox/sent split,
senders and date range. Duplicates are detected by both the stable import id and
the `(sender, received_at, body)` content key, so importing the same file twice
changes nothing. Imported messages are re-classified and re-parsed for OTPs,
money, reminders and card payments with today's rules; read, starred and SIM
are preserved. Imported messages live in SMSGrid and never modify Android's
system SMS provider. The transactions CSV export from Money is detected and
refused with a sentence explaining it has no message text. MMS is not included.

## What changed in 1.10.0

**Money rows are the owner's, not only the parser's.** Tap the pencil on any
movement to change its category, merchant or kind (for example mark it a
transfer), optionally remember that category for future transactions from the
same merchant, or remove the row from every total with Undo. The source SMS is
never edited.

**Card money has an explicit identity.** Every new repayment row stores a
`movement_id`; the reader trusts that identity instead of guessing from an amount
twin, so two real payments of the same size both count. Unmatched numberless
repayments are now listed one by one under Cards with an "Assign to card" action,
and a statement can be marked settled by hand (recorded as a manual payment with
an audit trail) when it was paid before SMSGrid saw an SMS.

**Background ingest.** Incoming SMS is persisted in a native queue and, when the
app is not on screen, parsed by a headless Flutter engine: OTP notifications,
message notifications, reminder alarms and the OTP widget update on arrival
instead of waiting for the next app open.

**Reminders.** Choose 1 hour / 3 hours / 1 day / 3 days before due per reminder,
repeat monthly, and use Done / Snooze 1 day actions directly on the reminder
notification. Finished monthly reminders spawn their next occurrence once.

**Backup and privacy.** Settings shows when the last encrypted backup was made
(never / N days ago) and warns after 14 days; a successful export arms a
two-week local reminder; the passphrase field shows a strength hint. The default
SMS app flow now states before switching — both at launch and in Settings — that
picture messages (MMS) are not saved, instead of only notifying after one is lost.

**Search, labels and exports.** Inbox filters cover date windows and amount
ranges. Account labels take the bank name from the message body when the sender
brand is unknown, merge spelling variants, and can be renamed. Dual-SIM messages
carry SIM 1 / SIM 2 labels from the provider's subscription id. Spending gets a
month-by-month "This year" view, transactions export to CSV, and a home-screen
widget shows the live one-time code.

### Honest limits of 1.10.0

- MMS is still not fetched or saved; the app now warns clearly before the role
  switch and notifies if one arrives.
- Emulator verification lives in `.github/workflows/android-e2e.yml` (API 34
  Pixel 6) and must be green on the pushed commit before release; local builds
  on this headless machine still rely on unit/widget/golden tests and Robolectric.
- The headless background engine cannot be observed on a physical phone here;
  its Dart logic is unit-tested and its Kotlin side is Robolectric-tested, and the
  native fallback posts a raw notification if the engine fails.

## What changed in 1.2.0

**Money now understands what it is looking at.** The old parser had one notion of
"amount plus a verb", which produced three separate lies: it read a credit card's
*available limit* as the transaction amount, it treated the words "Credit Card" as
the verb "credit" so a spend became income, and it counted paying a card bill as
spending. It now separates four things:

| Concept | Example | Where it goes |
| --- | --- | --- |
| The amount that moved | `Rs.100.00 spent … Avl Lmt: Rs.99,900` → **₹100** | spending |
| Available limit | `Avl Lmt: Rs.99,900` | its own column, its own CARDS strip — never a balance |
| Account / wallet balance | `Avl Bal: Rs.12,345.67` | the account balance tile |
| Amount due on a card | `Total Amount Due Rs.2,000` | the card, never a spend |

It also knows the **instrument** (credit card, debit card, bank account, wallet, UPI)
and the **kind** (spend, income, card payment, wallet top-up, refund, transfer,
withdrawal), so a ₹14,400 card bill payment is shown as money out but *not* as
spending.

Verified against real message syntax from ICICI, Slice, Equitas, IDFC FIRST, Indian
Bank, Amazon Pay ICICI, RBL, Kotak Mahindra, MobiKwik and Amazon Pay — 26 cases in
`test/bank_test.dart`.

**One-time codes now arrive as notifications.** They get their own high-importance
channel, so a code is readable from the lock screen instead of buried under
marketing. Only the code closest to expiring is announced, and only when notifications
are on; a first sync posts nothing, because it reads years of history and must not ring
the phone hundreds of times. A code already announced is never announced again.

**It can be your default SMS app.** Android only offers an app in *Settings → Default
apps → SMS app* when it declares four components, and all four are now present:

- an activity that answers `sms:` / `smsto:` / `mms:` / `mmsto:` intents (the compose
  screen),
- a `SMS_DELIVER` receiver that writes incoming messages into the system SMS store
  — as the default handler, nobody else will, so a message that is not written is a
  message lost from the phone,
- a `RESPOND_VIA_MESSAGE` service for "Reply" on a heads-up notification,
- a `WAP_PUSH_DELIVER` receiver, which Android requires of every default SMS app.
  It exists **only** to qualify: SMSGrid does not parse MMS, so a picture message
  that arrives while SMSGrid is default is not saved. The receiver now posts one
  notification saying exactly that, because silence would look like no MMS arrived.

Settings → Messages shows the device's own verdict requirement by requirement, the
package Android currently uses, and the last attempt's result, so a phone that hides
the role prompt can be identified instead of guessed at.

Sending exists now, because a default SMS app that cannot answer a `sms:` intent is
broken. It happens only from the compose screen, with a recipient and draft the user
wrote.

## What changed in 1.1.1

A correctness pass over the sync engine, found by auditing 1.1.0 rather than by using it.

- **The demo inbox no longer hides real messages.** The incremental sweep asked for
  `MAX(received_at)` across every row, including demo rows dated months in the future. On a fresh
  install, loading the demo and then granting SMS access would silently never import real messages
  older than the newest demo message. The window is now computed over device rows only, and a
  message dated *after* the newest import is still picked up.
- **Messages deleted on the phone are retired locally.** A full sweep now reconciles: anything the
  device no longer reports is soft-deleted, so the database stops drifting. Reconciliation only runs
  when the read actually covered the whole inbox — a truncated page would otherwise retire
  everything outside it.
- **Back-dated messages are found.** A full sweep runs every 24 hours, not just on first run, so
  restored messages and clock changes cannot sit permanently behind the incremental window.
- **Import is one transaction, not one per message.** A first sync of a few thousand SMS was a few
  thousand fsyncs; it is now a single batched transaction, and the existence check moved inside it.
- **A database failure no longer looks like an empty inbox.** The inbox shows an error with a retry
  instead of "Nothing here yet", and a failed sync is recoverable rather than replacing the whole UI.
- **Rows are readable by a screen reader.** Each row is one announcement (sender, category, read
  state, time, text) instead of the avatar's initials being read first as a separate element.
- **Icon buttons meet the 48dp tap-target minimum**, and filter pills announce their selection.
- **The extractor stopped recompiling regexes per message** — 18 compilations per SMS on the
  delivery path.
- **Schema v3** adds the index the live ranked list actually needs.
- **The "on device" count matches what is imported.** The native count included rows with empty
  bodies, which the importer skips.
- **Category pills count the searched view**, not the whole inbox.
- **CI** runs `flutter analyze` and `flutter test` on every push.

## What changed in 1.1

This release is a rebuild of the sorting and reminder engines, not a coat of paint.

**The inbox now has an order, not just a direction.** Messages are ranked into five tiers — pinned,
needs you today, unread, earlier, quiet — and the screen labels each group, so the top of the inbox
is a to-do list rather than a log. The rule lives in `lib/src/core/sort.dart` and is written twice:
once in Dart for the "why is this here" panel, once as a SQL `CASE` that fills an indexed column.
`test/sort_test.dart` evaluates both over every seeded message and fails if they ever disagree.

- A live OTP, a bill due within a day, or a parcel arriving today outranks everything except a
  message you starred.
- Read marketing older than a week sinks to the bottom instead of competing for attention.
- Ties break on recency and then row id, so the list never reshuffles itself between reloads.
- The inbox pages instead of capping at 200 messages: 150 messages are reachable in a test, and
  the sweep asks for up to 3,000 in one pass — a phone with more than that needs a second sweep,
  which is what the "full sync" in Settings is for.

**Reminders are now a system, not a list.**

- A bill is only a reminder if it names a bill (or an amount) *and* has a due date. "Your KYC is due
  for renewal" and "debited towards SIP AUTOPAY" no longer become pending bills.
- A ticket is only a reminder if the message names a carrier. A chat that mentions a PNR is a chat.
- Twelve statements for one card produce **one** reminder, not twelve: reminders are keyed on
  (kind, issuer, due day) and restated dates within three days fold together.
- A payment that matches an open bill closes it automatically.
- Reminders fire a real Android notification a day before they are due, re-armed across reboots.
- Muted senders are excluded from alarms. Due dates already a month past are dropped.
- You can add, rename, snooze, settle and delete reminders by hand.

**Defects that are simply fixed**

- The new-SMS receiver buffered messages that nothing ever read. It now drains into the store, and
  the app re-sweeps on resume and while it is in the foreground.
- Imported messages are stored with the device's own read flag instead of always unread.
- The OTP countdown was computed once per build and never ticked; it is now a real clock.
- Dark mode survives a restart, and follows the system when you ask it to.
- The schema has a migration path. Version 1 could only create; a version bump would have silently
  stamped the new version onto the old table layout.
- Search escapes `LIKE` wildcards, so `50%` no longer matches everything.
- A sender rule learned from a correction applies across operator prefixes, so correcting
  `AD-MYNTRA` also covers `VM-MYNTRA`.
- Sender rules are matched by specificity rather than file order, so a bank's OTP cannot fall
  through to the generic promotional catch-all because of where a line sits in `rules.json`.
- Selectable category chips actually select. The old build drew two filter strips, one of them inert.
- The launcher icon and launch window are no longer the stock Flutter template: the app no longer
  flashes white before going dark.

## The sort order

| Tier | What lands here |
| --- | --- |
| Pinned | Anything you starred. Always first. |
| Needs you today | A live unused OTP; a pending bill due within 24h, including overdue; a parcel out for delivery. |
| Unread | Unread and ordinary. |
| Earlier | Read, nothing outstanding. |
| Quiet | Read promotions and spam older than seven days. |

Tap the sparkle/schedule button in the inbox header to switch to plain newest-first. The choice is
remembered.

## Privacy

- **No network code.** The release manifest has no `INTERNET` permission.
- **Backup is off.** `allowBackup="false"` plus `dataExtractionRules` exclude the message database
  from both cloud backup and device-to-device transfer.
- **Permissions are asked where they are needed.** SMS (the inbox), notifications (reminders and
  alerts), and contacts — asked only when you open the recipient picker, used only to show a name
  instead of a number. Contacts are never stored in the database. Fingerprint/device credential
  unlock is optional. Phone permission (`READ_PHONE_STATE`) is requested only if you tap
  **Choose SIM** in Compose to list your SIMs; it is never asked at launch. Turning on automatic
  backup saves an encrypted `.sgrid` file to `Downloads/SMSGrid` and keeps its passphrase in
  Android Keystore; turning it off wipes the stored passphrase.
- **Sends only what you wrote.** No automatic reply, no scheduled send, no invented draft. A message
  you send is also written into the phone's Sent folder when SMSGrid is the default SMS app, because
  nobody else would keep a copy. "Hide" removes a message from SMSGrid's own database only.

## Build and test

```bash
export PATH="$HOME/flutter/bin:$PATH"
export ANDROID_HOME=$HOME/android-sdk
export JAVA_HOME=/usr/lib/jvm/java-17-openjdk-amd64

flutter pub get
flutter analyze          # clean
flutter test             # ~900 tests
flutter build apk --release
./tool/sign_release.sh   # re-signs with real v1 + v2 + v3
# build/app/outputs/flutter-apk/app-release-signed.apk
```

### Seeing the UI

The screens are rendered from the real widgets against a real SQLite database, at phone and desktop
width, and written to `test/goldens/`:

```bash
flutter test test/render_screens.dart --update-goldens
```

Then open the PNGs. This uses `FontLoader` to install the bundled typefaces, because the test
environment's default font draws every glyph as a box — screenshots taken without it are useless for
judging anything.

## Test suite

| Area | Count | What it covers |
| --- | --- | --- |
| Golden corpus | 223 | 110 category+confidence cases, 110 extraction cases, a coverage check, and 2 rule-table cases. |
| Sort | 16 | Tier rules, total ordering, and Dart-vs-SQL agreement over every seeded message. |
| Store | 34 | Real SQLite: idempotent ingest, batching, pagination, `LIKE` escaping, reminder dedupe, payment auto-resolution, mute, the device watermark, reconciliation, migration from v1 to v3. |
| Reminders | 12 | What must *not* become a reminder, and what must. |
| Banks | 26 | Real ICICI, Slice, Equitas, IDFC First, Indian Bank, RBL, Kotak, Amazon Pay, MobiKwik syntax: amount vs limit vs balance vs due. |
| Sync | 9 | The whole sweep through a fake platform bridge: window, batching, reconcile, truncation guard, error recovery. |

Note on parity: reminders deliberately **diverge** from the Python reference. The reference turns a
chat about tickets into a travel reminder and a completed SIP debit into a pending bill. The fixture
still records what Python produced; `test/reminder_test.dart` asserts what this app does instead.

## Honest limits

- **Not run on a device or emulator.** This was built on a headless Linux box with no `/dev/kvm`, so
  there is no emulator. Everything above is verified by unit tests, a real SQLite engine, a release
  APK build, and rendered screenshots — not by using the app on a phone. The notification path
  (`AlarmManager` → receiver → notification) compiles and is code-reviewed, but has not rung on a
  real device.
- **Google Play distribution would need work.** Play restricts `READ_SMS`/`RECEIVE_SMS` to apps that
  are the device's default SMS handler or that fall into a short list of exceptions. SMSGrid now
  declares the default-handler surface (SMS_DELIVER, WAP_PUSH_DELIVER, SENDTO, RESPOND_VIA_MESSAGE)
  and sends from the compose screen, which strengthens an exception request, but an inbox organizer
  is still not one of Play's listed exceptions. Sideloading, F-Droid and the GitHub release APK
  work regardless.
- **MMS is not supported.** The `WAP_PUSH_DELIVER` receiver is declared because Android
  requires it of a default SMS app, not because SMSGrid can read MMS. While SMSGrid is the
  default app, incoming picture messages are not fetched or saved; the app warns before the role
  switch and the receiver posts a notification if one arrives. Keep another app as default if you
  receive MMS.
- **New SMS while the app is closed** are queued persistently and parsed by a headless Flutter
  engine (`lib/src/background.dart`, `BackgroundIngest.kt`). If the engine fails, a raw message
  notification still posts and the next inbox sweep picks the SMS up.
- **Gradle's APK is only v2/v3 signed.** Because `minSdk` is 24, AGP writes a v1 *stub*
  (`X-Android-APK-Signed: 2, 3`). Some installers and OEM package verifiers reject that with
  "package is invalid", so `tool/sign_release.sh` re-signs with a real JAR signature too. The
  published APKs are the re-signed ones.
- **Release builds are not minified.** Dart is AOT-compiled and tree-shaken; R8 is left off to avoid
  shipping an unverifiable obfuscation change on a build that cannot be smoke-tested on a device.
- **`package:flutter/material.dart` is deprecated** in this Flutter version in favour of a successor
  package. The migration is suppressed per-file with a note rather than done blind.

## Layout

```
lib/src/core/sort.dart        row-grouping helper + shared overdue grace window
lib/src/core/jio_data.dart    JioPay daily-usage parser and history summary
lib/src/core/rules.dart       classifier — weighted evidence, user rules first, specificity-ordered
lib/src/core/extract.dart     OTP / transaction / reminder / delivery extraction
lib/src/data/store.dart       schema v2, migrations, queries, reminder lifecycle
lib/src/ui/design.dart        palette, type scale, surfaces and primitives
lib/src/ui/shell.dart         adaptive shell — rail on wide, bar on phone
lib/src/ui/*_screen.dart      inbox, codes, money, due, settings
android/.../MainActivity.kt   ContentResolver inbox read + channel wiring
android/.../SmsReceiver.kt    SMS_RECEIVED → in-process buffer → Dart
android/.../ReminderScheduler.kt  AlarmManager scheduling, persisted across reboots
test/render_screens.dart      the screenshot harness described above
```

## Licence

MIT.
