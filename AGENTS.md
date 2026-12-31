# AGENTS.md — read this first

This file is the entry point for any agent (or human) picking up SMSGrid. It says what the app
is, what the hard rules are, how to verify a change, and where the traps are. `docs/DESIGN.md`
has the architecture and data model in depth; `docs/HANDOFF.md` has the current state and the
open work. `README.md` is the user-facing description.

## What this is

SMSGrid is an Android SMS organiser written in Flutter (Dart for everything except the thin
Android layer). It replaces Microsoft SMS Organizer: it sorts every message into
Personal / Transactions / Orders / Promotions / Spam, pulls out OTPs with a live countdown,
builds a passbook from bank SMS, and turns bills, tickets and parcels into reminders that
notify. Everything is on-device: no account, no server, no telemetry.

- Package / applicationId: `app.smsgrid.smsgrid`
- Flutter 3.50.2, Dart, **Android only** (no iOS, no web, no desktop target)
- minSdk 24, target/compileSdk 36
- Repo: https://github.com/vsriaravindan/smsgrid-android (account `vsriaravindan`)
- Current version: `1.31.0+57` (set in `pubspec.yaml`; Gradle takes it from there)

## Hard rules

1. **There is no device and no emulator on this machine.** Local verification is unit/widget
   tests, golden screenshots, `flutter analyze`, the built APK, Robolectric Kotlin tests, and
   auditing the APK's merged manifest with `aapt2`. Emulator verification is the separate
   GitHub Actions workflow `.github/workflows/android-e2e.yml` (API 34, Pixel 6) — proof requires
   a green run on the pushed commit plus opened artifacts. Never claim something works on a
   physical phone. Say what was verified and how.
2. **Do not claim MMS support.** `WAP_PUSH_DELIVER` is declared only because Android requires
   it for the SMS role. The receiver does not fetch MMS; it posts one notification saying the
   picture message was not saved. Keep it that way unless MMS is actually implemented.
3. **The owner's phone is the specification.** They use this on real Indian bank / credit-card
   / travel SMS and report screenshots. When they report a parse bug: **write the failing SMS
   as a test first**, then fix it. Most such bugs live in `test/bank_test.dart`,
   `test/cards_test.dart` or `test/reminder_test.dart`.
4. **`flutter analyze` must be clean and `flutter test` must pass before you commit.** CI
   (`.github/workflows/ci.yml`) runs exactly those two on every push to `master`.
5. **Never send, delete or edit a message automatically.** Sending exists only from the compose
   screen with a recipient and body the user supplied. "Hide" removes a row from this app's own
   database, not from the phone.
6. **Comments explain WHY, not what.** This codebase carries design notes in `///` comments:
   every non-obvious rule should say what broke without it. Match that style or the docs rot.

## Commands

```bash
export PATH="/home/ubuntu/flutter/bin:$PATH"
export ANDROID_HOME=$HOME/android-sdk
export JAVA_HOME=/usr/lib/jvm/java-17-openjdk-amd64

flutter analyze                 # must be clean
flutter test                    # ~900 tests, must all pass
# Emulator E2E runs in GitHub Actions: .github/workflows/android-e2e.yml
# Local Kotlin/Robolectric tests (includes RoleRequestNativeTest: the role prompt
# must be started with startActivityForResult, or Android silently closes it):
cd android && ./gradlew :app:testDebugUnitTest

# Screenshots (evidence, not tests — render_screens.dart is deliberately not *_test.dart
# so `flutter test` does not run it):
flutter test test/render_screens.dart --update-goldens
# then LOOK at test/goldens/*.png

# Release APK (Gradle's output is v2+v3 only; re-sign for a real v1 JAR signature):
flutter build apk --release
./tool/sign_release.sh          # reads android/key.properties

# GitHub CLI lives here:
export PATH="$HOME/.config/orca/cli/bin:$PATH"
gh release create vX.Y.Z --title "..." --notes-file notes.md \
  smsgrid-X.Y.Z-universal.apk smsgrid-X.Y.Z-gradle-signed.apk SHA256SUMS-X.Y.Z.txt
```

Kotlin-only compile check (fast, useful before a full build):

```bash
cd android && ./gradlew compileReleaseKotlin -q
```

## Map of the code

```
lib/
  main.dart                  app root, first-run permission screen, lifecycle → AppState.resume()
  src/
    app_state.dart           the one ChangeNotifier: boot, sync, counts, settings, role, contacts
    core/                    PURE Dart, no Flutter imports, heavily unit-tested
      rules.dart             classifier: Rule, UserRule, Classification, RulesEngine (assets/rules.json)
      extract.dart           entities: dates, codes/OTP, reminders (bill/travel/appointment), deliveries
      money.dart             money events: Instrument, TxKind, Transaction, masking, amount/limit/balance/due
      cards.dart             card identity + bill/payment identity + cycle helpers
      sort.dart              rank tiers + rankSql + groupRunsBySender
      role_outcome.dart      default-SMS role: device checklist + user-facing wording (tested)
      sms_plans.dart         offline Jio/Airtel/Vi prepaid plan catalog + carrier/plan SMS detection
    data/
      store.dart             SQLite: schema v22, migrations, every query (the biggest file)
      sms_export.dart         pure SMS JSON/CSV/SMS Backup & Restore XML codec
      sms_bridge.dart        MethodChannel to Android: read inbox, send, contacts, role report
      notifications.dart     bridge for alarms/notifications
    ui/
      shell.dart             4-tab shell (Inbox, Money, Due, Settings) + desktop rail; AppShell(initialIndex:)
      design.dart            Skin, Aurora, Glass, Typo, SectionHeader, FilterPill, RoundButton,
                             StatTile, SpendChart, Hairline, RingProgress, EmptyState
      format.dart            money(), moneyCompact(), dayLabel(), titleCase(), kHiddenMoney
      inbox_screen.dart      rows, selection, codes banner, travel banner, MessageDetailScreen
      sender_thread_screen.dart  a sender's whole conversation
      money_screen.dart      accounts, cards, chart, where-it-went, merchants, movements
      daily_spend_screen.dart    90-day chart + day list (opened from the Money chart)
      money_detail_screen.dart   rows behind any total; each row opens its SMS
      cards_screen.dart      CardsScreen (cycles) + CardDetailScreen
      reminders_screen.dart  Due: overdue / today / week / later / older / settled
      compose_screen.dart    send + contact picker
      contact_picker_sheet.dart
            settings_screen.dart   theme, ordering, message role + device checks, privacy, rules
android/app/src/main/
  AndroidManifest.xml        the SMS-role components (see DESIGN.md); READ_CONTACTS is contextual
  kotlin/app/smsgrid/smsgrid/
    MainActivity.kt          channels `app.smsgrid/sms` + `app.smsgrid/notifications`
    SmsReceiver.kt           SMS_RECEIVED (non-default app) → in-process buffer
    SmsDeliverReceiver.kt    SMS_DELIVER (default app) → writes to content://sms/inbox
    WapPushDeliverReceiver.kt WAP_PUSH_DELIVER → notification only, no MMS parsing
    BackgroundIngest.kt      persistent SMS queue + headless Flutter engine for closed-app ingest
    ReminderActionReceiver.kt notification Done / Snooze actions update SQLite
    BackupReminder.kt        two-week backup nudge alarm and receiver
    OtpWidgetProvider.kt     home-screen live OTP widget
    SimLabels.kt             stable SIM 1 / SIM 2 labels from sub_id
    HeadlessSmsSendService.kt RESPOND_VIA_MESSAGE (reply from notification)
    SmsRoles.kt              role state/request chain + the device report
    ReminderScheduler.kt / ReminderAlarmReceiver.kt / BootReceiver.kt / Notifier.kt
test/                        see "Testing" below
test/goldens/                PNG screenshots at 390x844 and 1440x900 (plus tall variants)
tool/                        make_golden.py, make_signing_key.sh, sign_release.sh
assets/                      rules.json (classifier), plans.json (offline Jio/Airtel/Vi prepaid catalog), seed.json (demo corpus), fonts/
```

## Testing

| File | Covers |
| --- | --- |
| `bank_test.dart` | real bank SMS parsing: amount, balance, limit, card payments, reminders |
| `cards_test.dart` | card identity, bill dedupe by cycle, payment identity |
| `card_merge_test.dart` | schema v7 fold (legacy phantom cards) against real SQLite |
| `card_detail_test.dart` | headline/labels for a card cycle (pure helpers) |
| `card_outstanding_test.dart` | a card's outstanding against real SQLite: unpaid / paid in full / part paid |
| `store_test.dart` | ingest, queries, newest-first order, migrations v1→current |
| `money_data_test.dart` | multi-account balances, sender threads, category filters, v8 payment cycle |
| `sync_test.dart` | incremental sweep, watermark, dedupe, recoverable failures |
| `sort_test.dart` | rank tiers, rankSql parity, groupRunsBySender |
| `reminder_test.dart` | bill/travel/appointment extraction incl. IRCTC/RedBus/AbhiBus |
| `inbox_test.dart` | travel banner summary, bubble labels, sender title, thread widget |
| `due_test.dart` | Due buckets + ten-day demotion + caption |
| `compose_test.dart` | send enable/disable, contact pick, errors |
| `role_test.dart` | role checklist + every outcome message |
| `golden_test.dart` | Dart classifier vs the Python reference corpus (`fixtures/golden.json`) |
| `qa_findings_test.dart` | the defects an independent review found (D2–D8), each string verbatim |
| `sms_plans_test.dart` | offline plan catalog + carrier/plan/SMS-cost detection + PNR dialog |
| `render_screens.dart` | writes `test/goldens/*.png` (run manually with `--update-goldens`) |

Several files generate tests from loops or corpora (`golden_test.dart` iterates the reference
corpus, `bank_test.dart` its table of real SMS), so `grep -c test` undercounts. Go by
`flutter test`'s total, not by counting call sites.

Tests that touch the store use **real SQLite** via `sqflite_common_ffi` — never mocks. Copy the
pattern at the top of `test/store_test.dart` (`sqfliteFfiInit(); databaseFactory = databaseFactoryFfi;`).
Migrations are tested by building a genuine old-version database on a temp file, closing it, and
reopening through `Store.open(path: ...)`.

## Traps that have already bitten

- **A test that cannot fail is worse than no test.** `inMemoryDatabasePath` is ONE shared database
  per process, not one per `open()`. A test that opened it twice to compare two arrival orders
  inherited the first run's rows, every second-world insert was a duplicate that changed nothing,
  and it passed with the bug deliberately restored. Prove a regression test by reverting the fix and
  watching it fail; if it still passes, the test is the defect.
- **Timestamps decide folds, not calendar days.** Keying a payment fold on card+amount+day split one
  movement in two when the bank's debit landed at 23:50 and the issuer's confirmation at 00:10. Use a
  time window, and let a differing printed balance prove two genuine payments.
- **A folded row in one table is not a folded movement in the other.** `recordCardPayment`
  returning false means `card_payments` already had that movement, but `ingest` had already written
  the message's `transactions` row with `cash_flow = 1`. The passbook showed one ₹6,000 payment while
  the Money hero dropped ₹12,000. Whenever a write is deduped in one table, check whether a second
  table already counted it.
- **`COALESCE(a - b, 0)` turns "no b" into "a is zero".** `cardCycles` computed outstanding as
  `COALESCE(due_amount - paid, 0)`; with no repayment row, `due - NULL` is NULL and the coalesce
  reported an unpaid ₹60,000 bill as fully settled. Coalesce each side separately. Any aggregate
  over a LEFT JOIN needs `COALESCE(a,0) OP COALESCE(b,0)`, never one coalesce around the sum.
- **Screens are checked, not just tested.** The settled-bill bug above passed 600 tests and two
  review rounds; it was found by looking at a rendered goldens PNG. Render, open it, read the
  numbers on the card — arithmetic that no test asks for is arithmetic nobody checks.
- **Goldens drift with the clock.** `render_screens.dart` seeds relative dates ("in 3 days",
  "Friday"), so regenerating months later changes unrelated PNGs. If you regenerate, do it in one
  pass and expect churn; don't hand-pick.
- **`SmsBridge` must not register a method-call handler when no binding exists.** A plain
  `test()` body has no `WidgetsFlutterBinding`; `setMethodCallHandler` asserts. Registration is
  conditional on a callback being supplied, and wrapped in try/catch.
- **sqflite `onUpgrade` already runs inside a transaction.** `db.transaction` inside it is safe
  because `sqflite_common` reuses the open transaction — but do not assume a *new* transaction.
- **Column shadowing in joins.** `transactions()` used to select `m.category AS category`, which
  silently replaced the transaction's own spend category (every row read "transaction"). The
  message's category is now `message_category`. Check aliases when joining.
- **A number in an SMS is not an amount.** `money.dart` requires a rupee sign for the real
  amount and only accepts bare numbers behind an explicit label ("Avl Bal 45,000"). Preserve that
  or the parser will pick card tails and reference ids.
- **Instrument words are verbs too.** "Credit Card" contains "credit"; `money.dart` masks
  instrument phrases (same length, spaces) before looking for verbs. Never remove that masking.
- **Payable phrase ≠ spending.** A bill reminder needs a payable phrase AND no completed-movement
  verb, because genuine purchase alerts also say "pay now to avoid late fee".
- **`WRITE_SMS` is signature-level.** A sideloaded app only gets write access to
  `content://sms` by being the default SMS app. All provider writes are best-effort try/catch.
- **Package visibility (Android 11+).** Anything you query from another app needs a `<queries>`
  block in the manifest (https links already have one).

## Making a release

1. Bump `version:` in `pubspec.yaml` (`1.7.0+16` → next version + versionCode).
2. `flutter analyze`, `flutter test`, regenerate and *look at* the goldens if UI changed.
3. `flutter build apk --release`, then `./tool/sign_release.sh` (needs `android/key.properties`
   and the keystore; `tool/make_signing_key.sh` creates them).
4. Verify: `aapt2 dump badging` (version) and `apksigner verify` (v1+v2+v3 all true).
5. Commit + push `master`, `git tag -a vX.Y.Z`, push the tag.
6. `gh release create` with three assets, named exactly:
   `smsgrid-X.Y.Z-universal.apk` (the re-signed build), `smsgrid-X.Y.Z-gradle-signed.apk`,
   `SHA256SUMS-X.Y.Z.txt`. Title and notes state what changed **and what was not verified**.
7. The direct download URL is
   `https://github.com/vsriaravindan/smsgrid-android/releases/download/vX.Y.Z/smsgrid-X.Y.Z-universal.apk`
