#!/usr/bin/env bash
# Re-sign the release APK with all three signature schemes.
#
# `flutter build apk --release` produces a v2+v3 APK whose v1 (JAR) signature is
# only a *stub*: because minSdk is 24, AGP decides JAR signing is unnecessary and
# writes a signature block whose only content is `X-Android-APK-Signed: 2, 3`.
# That is legal and most devices accept it, but some installers and some OEM
# package verifiers reject it with "package is invalid". Signing explicitly with
# --min-sdk-version 21 forces a real JAR signature alongside v2 and v3, which
# costs nothing and removes the ambiguity.
#
# Usage: tool/sign_release.sh [in.apk] [out.apk]
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IN="${1:-$ROOT/build/app/outputs/flutter-apk/app-release.apk}"
OUT="${2:-$ROOT/build/app/outputs/flutter-apk/app-release-signed.apk}"

BUILD_TOOLS="${ANDROID_HOME:-$HOME/android-sdk}/build-tools"
BT="$(ls -d "$BUILD_TOOLS"/* 2>/dev/null | sort -V | tail -1)"
[ -x "$BT/apksigner" ] || { echo "apksigner not found under $BUILD_TOOLS" >&2; exit 1; }

PROPS="$ROOT/android/key.properties"
[ -f "$PROPS" ] || { echo "missing $PROPS (run tool/make_signing_key.sh)" >&2; exit 1; }
prop() { grep -E "^$1=" "$PROPS" | head -1 | cut -d= -f2-; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

"$BT/zipalign" -p -f 4 "$IN" "$TMP/aligned.apk"
"$BT/apksigner" sign \
  --ks "$(prop storeFile)" \
  --ks-key-alias "$(prop keyAlias)" \
  --ks-pass "pass:$(prop storePassword)" \
  --key-pass "pass:$(prop keyPassword)" \
  --min-sdk-version 21 \
  --v1-signing-enabled true --v2-signing-enabled true --v3-signing-enabled true \
  --out "$OUT" "$TMP/aligned.apk"

echo "signed: $OUT"
"$BT/apksigner" verify --min-sdk-version 21 --verbose "$OUT" | grep -E 'Verifies|Verified using'
