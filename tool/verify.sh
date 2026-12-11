#!/usr/bin/env bash
# One gate for every change: analyze, tests, Kotlin, and the release manifest's
# permissions. Run from the repo root. Exits non-zero on the first failure.
#
# The INTERNET check is not decoration: "no network code" is the app's central
# privacy promise, and a transitive dependency can add the permission without
# anyone typing it.
set -uo pipefail

export PATH="/home/ubuntu/flutter/bin:$PATH"
export ANDROID_HOME="${ANDROID_HOME:-$HOME/android-sdk}"
export JAVA_HOME="${JAVA_HOME:-/usr/lib/jvm/java-17-openjdk-amd64}"

FAILED=0
step() { printf '\n=== %s ===\n' "$1"; }
fail() { printf 'FAIL: %s\n' "$1"; FAILED=1; }

# `flutter pub get` first, and not only for the packages: it is what generates
# android/local.properties, and every Gradle step after this fails without it
# ("local.properties (No such file or directory)"). A fresh checkout hit exactly
# that, which is the whole point of running the gate on one.
step "flutter pub get"
if flutter pub get >/dev/null; then echo "ok"; else fail "pub get"; fi

step "flutter analyze"
if flutter analyze; then echo "ok"; else fail "analyze"; fi

step "flutter test"
if flutter test; then echo "ok"; else fail "tests"; fi

step "kotlin compile"
if (cd android && ./gradlew :app:compileReleaseKotlin -q); then echo "ok"; else fail "kotlin compile"; fi

# Scoped to :app: deliberately. An unscoped testDebugUnitTest also runs every
# plugin's own tests, and two of them fail on this machine for reasons that have
# nothing to do with this app: local_auth_android and url_launcher_android both
# throw UnsupportedOperationException from their Robolectric SDK provider. Fixing
# one is not the end of it — there is a second. A gate that goes red for someone
# else's code is a gate people learn to ignore.
step "kotlin tests (:app: only)"
if (cd android && ./gradlew :app:testDebugUnitTest -q); then echo "ok"; else fail "kotlin tests"; fi

step "release manifest permissions"
# aapt2 reads whichever apk was built last. No apk is a FAILURE, not a skip:
# "no network permission" is this app's central privacy promise, and a gate that
# prints "skip" and exits 0 reports a promise it never checked. This exact hole
# meant a fresh clone reported a green gate having never looked at a manifest.
APK="$(ls -1 build/app/outputs/flutter-apk/app-release*.apk 2>/dev/null | head -1)"
if [ -z "$APK" ]; then
  fail "no release apk to inspect - run 'flutter build apk --release' first (the INTERNET check cannot be skipped)"
else
  AAPT="$(ls -1 "$ANDROID_HOME"/build-tools/*/aapt2 2>/dev/null | tail -1)"
  PERMS="$("$AAPT" dump permissions "$APK" 2>/dev/null)"
  echo "$PERMS"
  if echo "$PERMS" | grep -qi 'android.permission.INTERNET'; then
    fail "release manifest declares INTERNET - the app promises no network"
  else
    echo "ok: no INTERNET permission"
  fi
fi

printf '\n=== %s ===\n' "$([ "$FAILED" -eq 0 ] && echo PASS || echo FAILED)"
exit "$FAILED"
