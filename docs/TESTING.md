# Testing SMSGrid

## Unit, widget and golden tests

```bash
export PATH="/home/ubuntu/flutter/bin:$PATH"
flutter analyze
flutter test                    # ~900 Dart tests against real SQLite (sqflite_common_ffi)
cd android && ./gradlew :app:testDebugUnitTest   # Robolectric: alarms, receiver, SQLite actions
```

Goldens and screen renders:

```bash
flutter test test/render_screens.dart --update-goldens
# look at test/goldens/*.png before committing
```

## Emulator E2E (GitHub Actions)

`.github/workflows/android-e2e.yml` runs on every push and pull request:

1. Builds a debug APK.
2. Boots a Pixel 6 AVD (API 34, `google_apis`, x86_64, KVM).
3. Runs `integration_test/app_flow_test.dart` on the emulator: first-run permission
   screen → demo inbox → Money hero → a total drill-down → Due → Settings.
4. Installs and launches the APK, captures launch screenshots, pulls the app database,
   alarm prefs and logcat into the `android-e2e` artifact, and fails on a crash line
   in logcat.

Artifacts are retained per run; open `artifacts/01-launch.png` and
`artifacts/logcat.txt` before treating a release as verified.

## What each flow checks

| Flow | Checks |
| --- | --- |
| `app_flow_test.dart` demo inbox | First run reaches the permission explainer; demo data loads; inbox shows; no uncaught Flutter exception |
| `app_flow_test.dart` Money | `NET CASH FLOW` hero is drawn; tapping a total opens its detail list and back returns |
| `app_flow_test.dart` Due | Due tab opens without an exception |
| `app_flow_test.dart` Settings | Settings renders Appearance; the MMS disclosure stays present for default-role changes |
| native `ImprovementsNativeTest` | Persistent SMS queue; backup reminder arms and posts; reminder Done/Snooze actions update SQLite and re-arm; SIM labels stable |
| native `ReminderSchedulerTest` | Reschedule never clears the notification shade; icons and arming |

## Adding a flow

Add a `testWidgets` group in `integration_test/app_flow_test.dart` using `waitFor`
(poll `pump`; never `pumpAndSettle` — the spend chart animates forever). For a native
receiver or scheduler change, add a Robolectric test under
`android/app/src/test/java/app/smsgrid/smsgrid/`.
