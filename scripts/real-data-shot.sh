#!/usr/bin/env bash
# Runs inside the android-emulator-runner action after boot. Every line here is
# plain shell in one script file because the action runs `script` line by line.
set -euo pipefail
mkdir -p artifacts
adb wait-for-device
adb shell wm size > artifacts/screen-size.txt
adb install -r build/app/outputs/flutter-apk/app-debug.apk
for p in READ_SMS RECEIVE_SMS SEND_SMS POST_NOTIFICATIONS READ_CONTACTS; do
  adb shell pm grant app.smsgrid.smsgrid "android.permission.$p" || true
done
adb push /tmp/seeded.db /data/local/tmp/seeded.db
adb shell chmod 644 /data/local/tmp/seeded.db
adb shell "run-as app.smsgrid.smsgrid sh -c 'mkdir -p databases && rm -f databases/smsgrid.db databases/smsgrid.db-wal databases/smsgrid.db-shm && cat /data/local/tmp/seeded.db > databases/smsgrid.db'"
adb shell am start -W -n app.smsgrid.smsgrid/.MainActivity
# First frame on the cold software-rendered emulator takes ~12s; wait beyond it,
# then dismiss the MMS pre-flight dialog if it is covering the app.
sleep 8
adb shell input keyevent 4 || true
sleep 2
adb exec-out screencap -p > artifacts/01-inbox.png
# Bottom navigation on 1080x2400: Money x=405, Due x=675, Settings x=945, y=2250.
adb shell input tap 405 2250
sleep 9
adb exec-out screencap -p > artifacts/02-money-30d.png
adb shell input tap 675 2250
sleep 3
adb exec-out screencap -p > artifacts/03-due.png
adb shell input tap 945 2250
sleep 3
adb exec-out screencap -p > artifacts/04-settings.png
adb shell input tap 135 2250
sleep 3
adb exec-out screencap -p > artifacts/05-inbox-after.png
adb shell run-as app.smsgrid.smsgrid cat databases/smsgrid.db > artifacts/smsgrid.db || true
adb shell run-as app.smsgrid.smsgrid cat databases/smsgrid.db-wal > artifacts/smsgrid.db-wal || true
adb logcat -d > artifacts/logcat.txt || true
