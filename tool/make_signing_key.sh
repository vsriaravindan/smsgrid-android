#!/usr/bin/env bash
# Create a release signing key for SMSGrid.
#
# A locally generated key is used rather than a debug key for two reasons:
#
#  1. The generated-on-this-machine debug keystore gets a `not before` date of
#     *now*. Any device whose clock is a little behind that instant — a phone in
#     a timezone further west, a device a few minutes slow — sees a certificate
#     that is not yet valid and rejects the APK with "invalid package".
#  2. A separate key means a later real release can upgrade over this build
#     without an uninstall, which a rotating debug key cannot guarantee.
#
# The key is written somewhere it can be reused, and `key.properties` points at
# it. The password is generated once and printed here: keep it, it is needed to
# sign every future release.
set -euo pipefail

KEYSTORE="${KEYSTORE:-$HOME/.smsgrid/smsgrid-release.jks}"
ALIAS="smsgrid"
DAYS="${DAYS:-10950}"          # 30 years
STARTDATE="${STARTDATE:-2020/01/01 00:00:00}"

mkdir -p "$(dirname "$KEYSTORE")"

if [ -f "$KEYSTORE" ]; then
  echo "keystore already exists: $KEYSTORE"
else
  PASS="${SMSGRID_STORE_PASS:-}"
  if [ -z "${SMSGRID_STORE_PASS:-}" ]; then
    PASS="$(head -c 24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 24)"
  fi
  keytool -genkeypair \
    -keystore "$KEYSTORE" \
    -alias "$ALIAS" \
    -keyalg RSA \
    -keysize 2048 \
    -validity "$DAYS" \
    -startdate "$STARTDATE" \
    -storepass "$PASS" \
    -keypass "$PASS" \
    -dname "CN=SMSGrid, OU=Android, O=SMSGrid, L=Bengaluru, ST=Karnataka, C=IN" >/dev/null
  echo "created $KEYSTORE"
  echo "STORE_PASSWORD=$PASS"
fi
