#!/bin/zsh
# Import the stable "DexCast Local Signing" p12 (from repo secrets) and re-sign
# DexCast.app + the nested DexCastViewer.app so the designated requirement is
# identifier + certificate leaf, which stays the same across CI builds.
#
# If the secrets are absent (fork PRs), keep the ad-hoc signature from build.zsh
# and exit 0. When the secrets are present, fail the job if the result is still ad-hoc.
set -euo pipefail

ROOT="${DEXCAST_ROOT:-${GITHUB_WORKSPACE:-.}}"
APP="$ROOT/DexCast.app"
VIEWER="$APP/Contents/Helpers/DexCastViewer.app"
HOST="$APP/Contents/MacOS/dexcast-tablet-host"
# Public SHA-1 of scripts/dexcast-local-signing.crt (no colons). Safe to ship in-repo.
EXPECTED_SHA1="D337080F0963FCACE601EC74BB3BE8EBE66BFA89"
IDENTITY="DexCast Local Signing"

if [ -z "${MACOS_SIGNING_P12_BASE64:-}" ] || [ -z "${MACOS_SIGNING_P12_PASSWORD:-}" ]; then
  echo "No MACOS_SIGNING_P12_* secrets; leaving the ad-hoc signature from build.zsh."
  codesign -dv "$APP" 2>&1 | grep -E 'Identifier=|Signature=|Authority=' || true
  exit 0
fi

WORKDIR="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/dexcast-sign"
mkdir -p "$WORKDIR"
P12="$WORKDIR/signing.p12"
export DEXCAST_P12_PATH="$P12"
CERT="$WORKDIR/signing.crt"
KEYCHAIN="$WORKDIR/dexcast-signing.keychain-db"
KC_PASS="$(uuidgen)"

cleanup() {
  security delete-keychain "$KEYCHAIN" 2>/dev/null || true
  rm -rf "$WORKDIR"
}
trap cleanup EXIT

# decode -> p12 (python so the password never appears in a process listing as an argv)
python3 -c 'import os,base64,pathlib; p=pathlib.Path(os.environ["DEXCAST_P12_PATH"]); p.write_bytes(base64.b64decode(os.environ["MACOS_SIGNING_P12_BASE64"])); os.chmod(p,0o600)'

# Isolated keychain so this identity is the one codesign finds.
security create-keychain -p "$KC_PASS" "$KEYCHAIN"
security set-keychain-settings -lut 21600 "$KEYCHAIN"
security unlock-keychain -p "$KC_PASS" "$KEYCHAIN"
# Put ours first, but keep the login keychain so Apple tools still work.
# shellcheck disable=SC2046
security list-keychains -d user -s "$KEYCHAIN" $(security list-keychains -d user | sed 's/"//g')
security import "$P12" -k "$KEYCHAIN" -P "$MACOS_SIGNING_P12_PASSWORD" -T /usr/bin/codesign -T /usr/bin/security -T /usr/bin/productsign
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$KC_PASS" "$KEYCHAIN" >/dev/null

# Trust for code signing (self-signed). Prefer the system keychain; fall back to ours.
security find-certificate -c "$IDENTITY" -p "$KEYCHAIN" > "$CERT"
if ! sudo security add-trusted-cert -d -r trustRoot -p codeSign -k /Library/Keychains/System.keychain "$CERT" 2>/tmp/dexcast-trust.err; then
  echo "System keychain trust failed; trying the job keychain."
  cat /tmp/dexcast-trust.err >&2 || true
  security add-trusted-cert -d -r trustRoot -p codeSign -k "$KEYCHAIN" "$CERT"
fi

FOUND_SHA1="$(openssl x509 -in "$CERT" -noout -fingerprint -sha1 | awk -F= '{print toupper($2)}' | tr -d ':')"
if [ "$FOUND_SHA1" != "$EXPECTED_SHA1" ]; then
  echo "Signing cert SHA-1 $FOUND_SHA1 does not match the expected $EXPECTED_SHA1" >&2
  exit 1
fi
echo "Imported $IDENTITY (leaf SHA-1 $FOUND_SHA1)"
security find-identity -v -p codesigning "$KEYCHAIN"

# Write requirements to a file. Passing "=identifier ..." on the command line is
# parsed as a requirements document starting at "identifier" and fails.
req_file() {
  local ident="$1" dest="$2"
  printf 'designated => identifier "%s" and certificate leaf = H"%s"\n' "$ident" "$FOUND_SHA1" > "$dest"
}

# v8: camera entitlement (hardened runtime) for the Webcam Mixer. Designated requirement unchanged,
# so macOS keeps every permission already granted to DexCast.
ENTITLEMENTS="$ROOT/scripts/dexcast-camera.entitlements"

sign() {
  local req="$1"; shift
  local args
  args=(--force --options runtime --sign "$IDENTITY" --timestamp)
  if [ -f "$ENTITLEMENTS" ]; then args+=(--entitlements "$ENTITLEMENTS"); fi
  if [ -n "$req" ]; then args+=(--requirements "$req"); fi
  if ! codesign "${args[@]}" "$@"; then
    echo "codesign with Apple timestamp failed; retrying without a timestamp."
    args=(--force --options runtime --sign "$IDENTITY" --timestamp=none)
    if [ -f "$ENTITLEMENTS" ]; then args+=(--entitlements "$ENTITLEMENTS"); fi
    if [ -n "$req" ]; then args+=(--requirements "$req"); fi
    codesign "${args[@]}" "$@"
  fi
}

# Inside-out, no --deep on the parent (that would stamp the viewer's DR with the app id).
req_file "local.andrew.dexcast.viewer" "$WORKDIR/req-viewer.txt"
req_file "local.andrew.dexcast" "$WORKDIR/req-app.txt"
if [ -d "$VIEWER" ]; then
  sign "$WORKDIR/req-viewer.txt" "$VIEWER"
fi
if [ -x "$HOST" ]; then
  sign "" "$HOST"
fi
sign "$WORKDIR/req-app.txt" "$APP"

verify() {
  # Do not name a local `path`: in zsh that is tied to PATH and breaks codesign lookup.
  local bundle="$1" expect_id="$2"
  codesign --verify --deep --strict "$bundle"
  echo "---- codesign -dv $bundle ----"
  local info
  info="$(codesign -dv --verbose=2 "$bundle" 2>&1)"
  echo "$info"
  if echo "$info" | grep -q 'Signature=adhoc'; then
    echo "ERROR: $bundle is still ad-hoc signed" >&2
    exit 1
  fi
  echo "$info" | grep -q "Identifier=$expect_id" || { echo "ERROR: $bundle identifier is not $expect_id" >&2; exit 1; }
  echo "$info" | grep -q "Authority=$IDENTITY" || { echo "ERROR: $bundle was not signed by $IDENTITY" >&2; exit 1; }
  echo "---- designated requirement ----"
  local req
  req="$(codesign -d -r- "$bundle" 2>&1)"
  echo "$req"
  echo "$req" | grep -q "identifier \"$expect_id\"" || { echo "ERROR: DR missing identifier $expect_id" >&2; exit 1; }
  echo "$req" | grep -qi "certificate leaf = H\"$FOUND_SHA1\"" || { echo "ERROR: DR missing stable certificate leaf" >&2; exit 1; }
}

verify "$APP" "local.andrew.dexcast"
if [ -d "$VIEWER" ]; then
  verify "$VIEWER" "local.andrew.dexcast.viewer"
fi
for b in "$APP" "$VIEWER"; do
  ents="$(codesign -d --entitlements - --xml "$b" 2>/dev/null || true)"
  if ! echo "$ents" | grep -q "com.apple.security.device.camera"; then
    echo "ERROR: $b lacks the camera entitlement" >&2; exit 1
  fi
  if ! echo "$ents" | grep -q "com.apple.security.device.audio-input"; then
    echo "ERROR: $b lacks the microphone entitlement" >&2; exit 1
  fi
done
echo "Signed with a stable $IDENTITY identity."
