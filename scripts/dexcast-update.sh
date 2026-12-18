#!/usr/bin/env bash
# dexcast-update.sh — One-shot macOS + Wireless ADB updater for westkitty/DexCast
# Installable as /usr/local/bin/dexcast-update or ~/.local/bin/dexcast-update
set -euo pipefail

REPO="${DEXCAST_REPO:-westkitty/DexCast}"
APP_PATH="${DEXCAST_APP_PATH:-/Applications/DexCast.app}"
ANDROID_PKG="com.westkitty.dexcast.tablet"
ADB_DEVICES_CONFIG="${DEXCAST_ADB_DEVICES:-$HOME/.config/dexcast/adb-devices}"

FORCE=0
MAC_ONLY=0
ANDROID_ONLY=0
CHECK_ONLY=0
TARGET_TAG=""

usage() {
  cat <<'EOF'
Usage: dexcast-update [OPTIONS]

Updates DexCast.app on macOS and pushes the matching APK to connected Android
devices (including paired wireless ADB devices) from GitHub Releases.

Options:
  --force         Reinstall even if the installed version already matches
  --mac-only      Only update /Applications/DexCast.app
  --android-only  Only update Android devices over ADB
  --check         Show installed vs latest release versions without installing
  --tag <vX.Y.Z>  Install a specific release tag instead of latest
  --repo <o/r>    GitHub repository (default: westkitty/DexCast)
  -h, --help      Show this help message

Wireless ADB auto-connect:
  - Remembers optional host:port entries (one per line) in:
      ~/.config/dexcast/adb-devices
  - Also discovers _adb-tls-connect._tcp services via adb mdns / dns-sd.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --force) FORCE=1; shift ;;
    --mac-only) MAC_ONLY=1; shift ;;
    --android-only) ANDROID_ONLY=1; shift ;;
    --check) CHECK_ONLY=1; shift ;;
    --tag)
      [[ $# -ge 2 ]] || { echo "FAIL: --tag requires a value" >&2; exit 2; }
      TARGET_TAG="$2"; shift 2 ;;
    --repo)
      [[ $# -ge 2 ]] || { echo "FAIL: --repo requires a value" >&2; exit 2; }
      REPO="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "FAIL: Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [[ "$MAC_ONLY" -eq 1 && "$ANDROID_ONLY" -eq 1 ]]; then
  echo "FAIL: --mac-only and --android-only cannot be used together" >&2
  exit 2
fi

if ! command -v python3 >/dev/null 2>&1; then
  echo "FAIL: python3 is required" >&2
  exit 1
fi

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/dexcast-update.XXXXXX")"
cleanup() { rm -rf "$TMP_DIR"; }
trap cleanup EXIT

log() { printf '[dexcast-update] %s\n' "$*"; }

# --- 1. Fetch release metadata (uses gh if authenticated, otherwise public curl API) ---
fetch_release_json() {
  local api_path
  if [[ -n "$TARGET_TAG" ]]; then
    api_path="repos/$REPO/releases/tags/$TARGET_TAG"
  else
    api_path="repos/$REPO/releases/latest"
  fi

  if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
    if gh api "$api_path" >"$TMP_DIR/release.json" 2>/dev/null; then
      return 0
    fi
  fi

  curl -fsSL \
    -H "Accept: application/vnd.github+json" \
    -H "User-Agent: dexcast-update/1.0" \
    "https://api.github.com/$api_path" \
    -o "$TMP_DIR/release.json"
}

parse_release_metadata() {
  python3 - "$TMP_DIR/release.json" <<'PY'
import json, re, sys

with open(sys.argv[1], "r", encoding="utf-8") as f:
    data = json.load(f)

tag = (data.get("tag_name") or "").strip()
m = re.match(r"^v?(\d+\.\d+\.\d+)$", tag)
if not m:
    sys.stderr.write(f"Invalid release tag_name: {tag!r}\n")
    sys.exit(1)
version = m.group(1)

assets = data.get("assets") or []

def pick_asset(exact_names, patterns):
    for name in exact_names:
        for a in assets:
            if a.get("name") == name and str(a.get("browser_download_url", "")).startswith("https://"):
                return a["name"], a["browser_download_url"]
    for pat in patterns:
        for a in assets:
            n = a.get("name") or ""
            if re.match(pat, n) and str(a.get("browser_download_url", "")).startswith("https://"):
                return n, a["browser_download_url"]
    return "", ""

mac_name, mac_url = pick_asset(
    ["DexCast-macOS-signed.zip"],
    [r"^DexCast-macOS.*\.zip$"],
)
apk_name, apk_url = pick_asset(
    ["DexCast-Android.apk"],
    [r"^DexCast-Android.*\.apk$", r"^.*\.apk$"],
)
sums_name, sums_url = pick_asset(
    ["SHA256SUMS.txt"],
    [r"^.*\.sha256(\.txt)?$", r"^SHA256SUMS.*$"],
)

for k, v in [
    ("RELEASE_TAG", tag),
    ("RELEASE_VERSION", version),
    ("MAC_ASSET_NAME", mac_name),
    ("MAC_ASSET_URL", mac_url),
    ("APK_ASSET_NAME", apk_name),
    ("APK_ASSET_URL", apk_url),
    ("SUMS_ASSET_NAME", sums_name),
    ("SUMS_ASSET_URL", sums_url),
]:
    safe = v.replace("'", "'\"'\"'")
    print(f"{k}='{safe}'")
PY
}

version_is_newer() {
  python3 - "$1" "$2" <<'PY'
import re, sys
def parse(v):
    m = re.match(r"^v?(\d+)\.(\d+)\.(\d+)$", (v or "").strip())
    return tuple(int(x) for x in m.groups()) if m else None
cand, cur = parse(sys.argv[1]), parse(sys.argv[2])
if cand is None:
    sys.exit(1)
if cur is None:
    sys.exit(0)
sys.exit(0 if cand > cur else 1)
PY
}

sha256_file() {
  local path="$1"
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$path" | awk '{print tolower($1)}'
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$path" | awk '{print tolower($1)}'
  else
    python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$path"
  fi
}

download_file() {
  local url="$1" dest="$2"
  curl -fsSL --retry 2 --connect-timeout 15 -H "User-Agent: dexcast-update/1.0" "$url" -o "$dest"
}

fetch_checksums_if_present() {
  if [[ -n "${SUMS_ASSET_URL:-}" && ! -f "$TMP_DIR/SHA256SUMS.txt" ]]; then
    download_file "$SUMS_ASSET_URL" "$TMP_DIR/SHA256SUMS.txt"
  fi
}

verify_checksum() {
  local file_path="$1" asset_name="$2"
  fetch_checksums_if_present
  if [[ ! -f "$TMP_DIR/SHA256SUMS.txt" ]]; then
    log "WARN: No checksum asset in release $RELEASE_TAG; skipping SHA-256 verification for $asset_name"
    return 0
  fi

  local expected
  expected="$(python3 - "$TMP_DIR/SHA256SUMS.txt" "$asset_name" <<'PY'
import re, sys
sums_path, target = sys.argv[1], sys.argv[2]
with open(sums_path, "r", encoding="utf-8") as f:
    for line in f:
        line = line.strip()
        if not line:
            continue
        parts = line.split(None, 1)
        if len(parts) != 2:
            continue
        digest, name = parts[0].lower(), parts[1].strip().lstrip("*")
        if name == target and re.match(r"^[0-9a-f]{64}$", digest):
            print(digest)
            sys.exit(0)
sys.exit(1)
PY
)" || {
    echo "FAIL: $asset_name not listed in $SUMS_ASSET_NAME" >&2
    return 1
  }

  local actual
  actual="$(sha256_file "$file_path")"
  if [[ "$actual" != "$expected" ]]; then
    echo "FAIL: SHA-256 mismatch for $asset_name (expected $expected, got $actual)" >&2
    return 1
  fi
  log "PASS: SHA-256 verified for $asset_name"
}

read_mac_version() {
  local plist="$1/Contents/Info.plist"
  [[ -f "$plist" ]] || return 1
  if [[ -x /usr/libexec/PlistBuddy ]]; then
    /usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist" 2>/dev/null
  else
    python3 -c 'import plistlib,sys; print(plistlib.load(open(sys.argv[1],"rb")).get("CFBundleShortVersionString",""))' "$plist" 2>/dev/null
  fi
}

# --- 2. macOS app updater ---
update_mac() {
  if [[ "$(uname -s)" != "Darwin" ]]; then
    log "SKIP: macOS update skipped on non-macOS host ($(uname -s))"
    return 0
  fi

  local installed_ver=""
  if [[ -d "$APP_PATH" ]]; then
    installed_ver="$(read_mac_version "$APP_PATH" || true)"
  fi

  if [[ "$CHECK_ONLY" -eq 1 ]]; then
    log "macOS: installed=${installed_ver:-none} latest=$RELEASE_VERSION"
    return 0
  fi

  if [[ "$FORCE" -eq 0 && -n "$installed_ver" && "$installed_ver" == "$RELEASE_VERSION" ]]; then
    log "SKIP: macOS DexCast.app is already at $RELEASE_VERSION (use --force to reinstall)"
    return 0
  fi

  if [[ "$FORCE" -eq 0 && -n "$installed_ver" ]] && ! version_is_newer "$RELEASE_VERSION" "$installed_ver"; then
    log "SKIP: macOS DexCast.app ($installed_ver) is newer than or equal to $RELEASE_VERSION (use --force to install)"
    return 0
  fi

  if [[ -z "${MAC_ASSET_URL:-}" ]]; then
    echo "FAIL: No macOS zip asset found in release $RELEASE_TAG" >&2
    return 1
  fi

  local zip_path="$TMP_DIR/$MAC_ASSET_NAME"
  log "Downloading $MAC_ASSET_NAME ($RELEASE_TAG)..."
  download_file "$MAC_ASSET_URL" "$zip_path"
  verify_checksum "$zip_path" "$MAC_ASSET_NAME"

  local stage_dir="$TMP_DIR/mac-stage"
  mkdir -p "$stage_dir"
  if command -v ditto >/dev/null 2>&1; then
    ditto -x -k "$zip_path" "$stage_dir"
  else
    unzip -q "$zip_path" -d "$stage_dir"
  fi

  local staged_app="$stage_dir/DexCast.app"
  if [[ ! -d "$staged_app" ]]; then
    echo "FAIL: Extracted archive did not contain DexCast.app" >&2
    return 1
  fi

  local staged_ver
  staged_ver="$(read_mac_version "$staged_app" || true)"
  if [[ "$staged_ver" != "$RELEASE_VERSION" ]]; then
    echo "FAIL: Staged DexCast.app version ($staged_ver) does not match release ($RELEASE_VERSION)" >&2
    return 1
  fi

  if command -v codesign >/dev/null 2>&1; then
    if ! codesign --verify --deep --strict "$staged_app" 2>/dev/null; then
      if ! codesign --verify --deep "$staged_app"; then
        echo "FAIL: Staged DexCast.app failed codesign verification" >&2
        return 1
      fi
    fi
  fi

  # Gracefully stop running DexCast / DexCastViewer
  if pgrep -x DexCast >/dev/null 2>&1 || pgrep -x DexCastViewer >/dev/null 2>&1; then
    log "Stopping running DexCast..."
    osascript -e 'tell application "DexCast" to quit' >/dev/null 2>&1 || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      pgrep -x DexCast >/dev/null 2>&1 || break
      sleep 0.5
    done
    pkill -x DexCast >/dev/null 2>&1 || true
    pkill -x DexCastViewer >/dev/null 2>&1 || true
    sleep 0.5
  fi

  # Atomic swap of /Applications/DexCast.app
  local app_dir app_name backup_path
  app_dir="$(dirname "$APP_PATH")"
  app_name="$(basename "$APP_PATH")"
  backup_path="$app_dir/.$app_name.backup.$$"

  run_app_fs() {
    if [[ ! -w "$app_dir" ]]; then
      sudo "$@"
    else
      "$@"
    fi
  }

  local moved_backup=0
  if [[ -d "$APP_PATH" ]]; then
    run_app_fs mv "$APP_PATH" "$backup_path"
    moved_backup=1
  fi

  if ! run_app_fs mv "$staged_app" "$APP_PATH"; then
    if [[ "$moved_backup" -eq 1 && -d "$backup_path" ]]; then
      run_app_fs mv "$backup_path" "$APP_PATH" || true
    fi
    echo "FAIL: Could not move staged DexCast.app to $APP_PATH" >&2
    return 1
  fi

  if [[ "$moved_backup" -eq 1 && -d "$backup_path" ]]; then
    run_app_fs rm -rf "$backup_path" || true
  fi

  xattr -dr com.apple.quarantine "$APP_PATH" >/dev/null 2>&1 || true

  local final_ver
  final_ver="$(read_mac_version "$APP_PATH" || true)"
  if [[ "$final_ver" != "$RELEASE_VERSION" ]]; then
    echo "FAIL: Installed DexCast.app version readback mismatch ($final_ver != $RELEASE_VERSION)" >&2
    return 1
  fi
  if command -v codesign >/dev/null 2>&1; then
    codesign --verify --deep "$APP_PATH"
  fi

  if [[ "${DEXCAST_NO_RELAUNCH:-0}" != "1" ]]; then
    open -a "$APP_PATH" >/dev/null 2>&1 || true
  fi

  log "PASS: macOS DexCast.app ${installed_ver:-none} -> $final_ver (codesign OK)"
}

# --- 3. Android ADB updater ---
find_adb() {
  local candidates=()
  if command -v adb >/dev/null 2>&1; then
    candidates+=("$(command -v adb)")
  fi
  [[ -n "${ANDROID_HOME:-}" ]] && candidates+=("$ANDROID_HOME/platform-tools/adb")
  [[ -n "${ANDROID_SDK_ROOT:-}" ]] && candidates+=("$ANDROID_SDK_ROOT/platform-tools/adb")
  candidates+=(
    "$HOME/Library/Android/sdk/platform-tools/adb"
    "/opt/homebrew/bin/adb"
    "/usr/local/bin/adb"
  )
  for c in "${candidates[@]}"; do
    if [[ -n "$c" && -x "$c" ]]; then
      printf '%s\n' "$c"
      return 0
    fi
  done
  return 1
}

run_with_timeout() {
  local secs="$1"; shift
  python3 - "$secs" "$@" <<'PY'
import subprocess, sys
timeout = float(sys.argv[1])
cmd = sys.argv[2:]
try:
    p = subprocess.run(cmd, timeout=timeout)
    sys.exit(p.returncode)
except subprocess.TimeoutExpired:
    sys.exit(124)
PY
}

adb_auto_connect() {
  local adb="$1"
  local targets=()

  # 1) Remembered host:port entries from ~/.config/dexcast/adb-devices
  if [[ -f "$ADB_DEVICES_CONFIG" ]]; then
    while IFS= read -r line; do
      line="${line%%#*}"
      line="$(printf '%s' "$line" | xargs)"
      [[ -n "$line" ]] && targets+=("$line")
    done < "$ADB_DEVICES_CONFIG"
  fi

  # 2) Discover wireless debugging endpoints via adb mdns services
  local mdns_out
  mdns_out="$(run_with_timeout 4 "$adb" mdns services 2>/dev/null || true)"
  if [[ -n "$mdns_out" ]]; then
    while IFS= read -r ep; do
      [[ -n "$ep" ]] && targets+=("$ep")
    done < <(python3 - "$mdns_out" <<'PY'
import re, sys
for line in sys.argv[1].splitlines():
    if "_adb-tls-connect._tcp" in line:
        m = re.search(r"(\d+\.\d+\.\d+\.\d+:\d+)", line)
        if m:
            print(m.group(1))
PY
)
  fi

  # 3) On macOS, also check dns-sd for _adb-tls-connect._tcp if no mdns targets found yet
  if [[ "$(uname -s)" == "Darwin" && -z "${targets[*]:-}" ]] && command -v dns-sd >/dev/null 2>&1; then
    local browse_out
    browse_out="$(run_with_timeout 2 dns-sd -B _adb-tls-connect._tcp local 2>/dev/null || true)"
    if [[ -n "$browse_out" ]]; then
      while IFS= read -r inst; do
        [[ -z "$inst" ]] && continue
        local lookup_out
        lookup_out="$(run_with_timeout 2 dns-sd -L "$inst" _adb-tls-connect._tcp local 2>/dev/null || true)"
        local hostport
        hostport="$(python3 - "$lookup_out" <<'PY'
import re, sys
m = re.search(r"can be reached at\s+([^\s:]+):(\d+)", sys.argv[1])
if m:
    print(f"{m.group(1).rstrip('.')}:{m.group(2)}")
PY
)"
        [[ -n "$hostport" ]] && targets+=("$hostport")
      done < <(python3 - "$browse_out" <<'PY'
import sys
seen = set()
for line in sys.argv[1].splitlines():
    if "_adb-tls-connect._tcp" in line and "Add" in line:
        parts = line.split()
        if len(parts) >= 7:
            name = " ".join(parts[6:])
            if name not in seen:
                seen.add(name)
                print(name)
PY
)
    fi
  fi

  # Connect deduplicated targets
  local seen_targets=" "
  for ep in ${targets[@]+"${targets[@]}"}; do
    [[ -z "$ep" ]] && continue
    case "$seen_targets" in
      *" $ep "*) continue ;;
    esac
    seen_targets+="$ep "
    log "Attempting wireless ADB connect to $ep..."
    run_with_timeout 5 "$adb" connect "$ep" >/dev/null 2>&1 || true
  done
}

update_android() {
  local adb
  if ! adb="$(find_adb)"; then
    log "FAIL: adb not found (checked PATH, ANDROID_HOME, ~/Library/Android/sdk/platform-tools/adb)"
    return 1
  fi

  "$adb" start-server >/dev/null 2>&1 || true
  adb_auto_connect "$adb"

  local raw_devices
  raw_devices="$("$adb" devices -l 2>/dev/null || true)"

  local serials=()
  while IFS= read -r serial; do
    [[ -n "$serial" ]] && serials+=("$serial")
  done < <(python3 - "$raw_devices" <<'PY'
import sys
for line in sys.argv[1].splitlines()[1:]:
    parts = line.split()
    if len(parts) >= 2 and parts[1] == "device":
        print(parts[0])
PY
)

  if [[ -z "${serials[*]:-}" ]]; then
    log "SKIP: No online Android devices found via ADB (connect USB or Wireless Debugging, or add host:port to $ADB_DEVICES_CONFIG)"
    return 0
  fi

  local apk_path=""
  if [[ "$CHECK_ONLY" -eq 0 ]]; then
    if [[ -z "${APK_ASSET_URL:-}" ]]; then
      echo "FAIL: No Android APK asset found in release $RELEASE_TAG" >&2
      return 1
    fi
    apk_path="$TMP_DIR/$APK_ASSET_NAME"
    log "Downloading $APK_ASSET_NAME ($RELEASE_TAG)..."
    download_file "$APK_ASSET_URL" "$apk_path"
    verify_checksum "$apk_path" "$APK_ASSET_NAME"
  fi

  local failures=0
  local seen_hw_serials=" "
  for serial in ${serials[@]+"${serials[@]}"}; do
    local hw_serial
    hw_serial="$("$adb" -s "$serial" shell getprop ro.serialno 2>/dev/null | tr -d '\r\n' || true)"
    if [[ -n "$hw_serial" ]]; then
      case "$seen_hw_serials" in
        *" $hw_serial "*)
          log "SKIP: $serial (already handled same physical device $hw_serial)"
          continue ;;
      esac
      seen_hw_serials+="$hw_serial "
    fi

    local model installed_ver
    model="$("$adb" -s "$serial" shell getprop ro.product.model 2>/dev/null | tr -d '\r\n' || true)"
    [[ -z "$model" ]] && model="$serial"
    installed_ver="$("$adb" -s "$serial" shell dumpsys package "$ANDROID_PKG" 2>/dev/null | awk -F= '/versionName=/{gsub(/\r/,"",$2); print $2; exit}' || true)"

    if [[ "$CHECK_ONLY" -eq 1 ]]; then
      log "Android $model ($serial): installed=${installed_ver:-none} latest=$RELEASE_VERSION"
      continue
    fi

    if [[ "$FORCE" -eq 0 && -n "$installed_ver" && "$installed_ver" == "$RELEASE_VERSION" ]]; then
      log "SKIP: Android $model ($serial) already at $RELEASE_VERSION"
      continue
    fi

    if [[ "$FORCE" -eq 0 && -n "$installed_ver" ]] && ! version_is_newer "$RELEASE_VERSION" "$installed_ver"; then
      log "SKIP: Android $model ($serial) ($installed_ver) >= $RELEASE_VERSION"
      continue
    fi

    log "Installing $APK_ASSET_NAME on $model ($serial)..."
    local install_out
    if ! install_out="$(run_with_timeout 120 "$adb" -s "$serial" install -r "$apk_path" 2>&1)"; then
      log "FAIL: Android $model ($serial) install failed: $(printf '%s' "$install_out" | tr '\n' ' ')"
      failures=$((failures + 1))
      continue
    fi

    local after_ver
    after_ver="$("$adb" -s "$serial" shell dumpsys package "$ANDROID_PKG" 2>/dev/null | awk -F= '/versionName=/{gsub(/\r/,"",$2); print $2; exit}' || true)"
    if [[ "$after_ver" != "$RELEASE_VERSION" ]]; then
      log "FAIL: Android $model ($serial) version readback mismatch (got ${after_ver:-none}, expected $RELEASE_VERSION)"
      failures=$((failures + 1))
      continue
    fi

    log "PASS: Android $model ($serial) ${installed_ver:-none} -> $after_ver"
  done

  return "$failures"
}

# --- Main ---
log "Checking release metadata for $REPO${TARGET_TAG:+ ($TARGET_TAG)}..."
fetch_release_json
eval "$(parse_release_metadata)"
log "Target release: $RELEASE_TAG (version $RELEASE_VERSION)"

EXIT_CODE=0
if [[ "$ANDROID_ONLY" -eq 0 ]]; then
  update_mac || EXIT_CODE=1
fi
if [[ "$MAC_ONLY" -eq 0 ]]; then
  update_android || EXIT_CODE=1
fi

exit "$EXIT_CODE"
