#!/usr/bin/env bash
# Load the restored SMS database into the emulator and capture the main pages.
set -euo pipefail
mkdir -p artifacts
adb wait-for-device
# Suppress Pixel Launcher's own ANR dialog on the slow software-rendered
# emulator; it sits on top of the app and hides the screens we came to see.
adb shell settings put global hide_error_dialogs 1 || true
adb shell wm size > artifacts/screen-size.txt
adb install -r build/app/outputs/flutter-apk/app-debug.apk
for p in READ_SMS RECEIVE_SMS SEND_SMS POST_NOTIFICATIONS READ_CONTACTS; do
  adb shell pm grant app.smsgrid.smsgrid "android.permission.$p" || true
done
adb push /tmp/neo.db /data/local/tmp/neo.db
adb shell chmod 644 /data/local/tmp/neo.db
adb shell "run-as app.smsgrid.smsgrid sh -c 'mkdir -p databases && rm -f databases/smsgrid.db databases/smsgrid.db-wal databases/smsgrid.db-shm && cat /data/local/tmp/neo.db > databases/smsgrid.db'"
adb shell am start -W -n app.smsgrid.smsgrid/.MainActivity
# Cold Flutter debug start + 3267 messages to load; stay generous.
sleep 14
# Close the MMS pre-flight dialog ("Not now") only if it is actually on screen.
# Never press Back here: at the root of the app that leaves to the launcher and
# every later tap lands on the home screen.
adb shell uiautomator dump /sdcard/ui.xml >/dev/null 2>&1 || true
if adb shell cat /sdcard/ui.xml 2>/dev/null | grep -q 'Not now'; then
  adb shell input tap 545 1498 || true
  sleep 2
fi
adb shell am start -W -n app.smsgrid.smsgrid/.MainActivity >/dev/null 2>&1 || true
sleep 3
adb shell dumpsys window 2>/dev/null | grep -E 'mCurrentFocus|mFocusedApp' | head -2 > artifacts/focus-before-shot.txt || true
adb exec-out screencap -p > artifacts/01-inbox.png
# Bottom navigation on 1080x2400: Money x=405, Due x=675, Settings x=945, y=2250.
adb shell input tap 405 2250
sleep 14
adb exec-out screencap -p > artifacts/02-money-30d.png
adb shell input tap 675 2250
sleep 5
adb exec-out screencap -p > artifacts/03-due.png
# Overdue tab inside Due carries the past IRCTC journey with its seat and time.
adb shell input tap 850 300 || true
sleep 2
adb exec-out screencap -p > artifacts/03b-due-overdue.png
adb shell input tap 945 2250
sleep 5
adb exec-out screencap -p > artifacts/04-settings.png
adb shell input tap 135 2250
sleep 3
adb exec-out screencap -p > artifacts/05-inbox-again.png
adb shell run-as app.smsgrid.smsgrid cat databases/smsgrid.db > artifacts/smsgrid.db || true
adb shell run-as app.smsgrid.smsgrid cat databases/smsgrid.db-wal > artifacts/smsgrid.db-wal || true
adb logcat -d > artifacts/logcat.txt || true
