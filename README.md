# SMSGrid

An open-source Android SMS organizer. It reads your texts, ranks them by what needs you, lifts
one-time codes out with a live countdown, builds a passbook from bank messages, and turns bills,
tickets and parcels into reminders that actually notify you.

Everything runs on the phone. There is no account, no server, no analytics, and no `INTERNET`
permission in the shipped APK.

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
- The inbox pages instead of capping at 200 messages, and the previous cap is gone: 150 messages
  are reachable in a test, and the sweep no longer stops at 3,000.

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
- **Two permissions at runtime.** SMS, and notifications if you want reminders. `READ_CONTACTS`,
  which the previous build declared and never used, is gone.
- **Read-only on your messages.** The app never sends, deletes or edits an SMS. "Hide" removes a
  message from SMSGrid's own database only.

## Build and test

```bash
export PATH="$HOME/flutter/bin:$PATH"
export ANDROID_HOME=$HOME/android-sdk
export JAVA_HOME=/usr/lib/jvm/java-17-openjdk-amd64

flutter pub get
flutter analyze          # clean
flutter test             # 290 tests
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
| Store | 30 | Real SQLite: idempotent ingest, batching, pagination, `LIKE` escaping, reminder dedupe, payment auto-resolution, mute, the device watermark, reconciliation, migration from v1 to v3. |
| Reminders | 12 | What must *not* become a reminder, and what must. |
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
  are the device's default SMS handler or that fall into a short list of exceptions (backup, a
  companion app, OTP verification for the app's own service). An inbox organizer is not on that
  list, and this APK declares no `SMS_DELIVER` receiver and no `SENDTO` activity, so it cannot be
  offered as the default handler. Expect Play review to reject the permission declaration as it
  stands — though Google does grant exceptions case by case, and Microsoft SMS Organizer shipped
  this exact pattern for years. This is purely a distribution gate: Android itself grants the
  permission to any app the user approves, so sideloading, F-Droid or the Galaxy Store work as-is.
  To ship on Play, implement the default-handler surface (SMS_DELIVER, SENDTO, send/delete), which
  means dropping the "never sends" promise.
- **New SMS while the app is closed** are picked up by the sweep on next open. There is no background
  isolate; the receiver's buffer only covers the app being alive.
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
lib/src/core/sort.dart        the ranking rule (Dart + SQL, held together by a test)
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
