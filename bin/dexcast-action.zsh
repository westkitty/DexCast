#!/bin/zsh
# DexCast Action Handler Script
set +e

ROOT="${DEXCAST_ROOT:-${0:A:h:h}}"
PROFILES="$ROOT/profiles"
ACTIVE="$PROFILES/active-profile"
LOG="$HOME/Library/Logs/dexcast.log"

ADB="$(command -v adb 2>/dev/null || echo /opt/homebrew/bin/adb)"
SCRCPY="$(command -v scrcpy 2>/dev/null || echo /opt/homebrew/bin/scrcpy)"
BREW="$(command -v brew 2>/dev/null || echo /opt/homebrew/bin/brew)"
SUNSHINE="$(command -v sunshine 2>/dev/null || echo /opt/homebrew/bin/sunshine)"
SUNSHINE_APP="/Applications/Sunshine.app"
SWITCH_AUDIO="$(command -v SwitchAudioSource 2>/dev/null || echo /opt/homebrew/bin/SwitchAudioSource)"

mkdir -p "$PROFILES" "$(dirname "$LOG")"
touch "$LOG"

log(){
  echo "[$(date '+%F %T')] $*" >> "$LOG"
}

load_profile(){
  PROFILE="$(cat "$ACTIVE" 2>/dev/null || echo default)"
  CFG="$PROFILES/$PROFILE.env"
  if [ -f "$CFG" ]; then
    source "$CFG" 2>/dev/null || true
  else
    FIRE_IP=""
    ANDROID_IP=""
    DISPLAY_MODE="Choose in Sunshine"
  fi
}

route_audio_start(){
  if [ -x "$SWITCH_AUDIO" ]; then
    local cur_audio
    cur_audio="$("$SWITCH_AUDIO" -c)"
    echo "$cur_audio" > "$PROFILES/audio.device"
    log "Saved current audio output device: $cur_audio"
    "$SWITCH_AUDIO" -s "BlackHole 2ch" >> "$LOG" 2>&1 || true
    log "Routed audio to BlackHole 2ch"
  fi
}

route_audio_stop(){
  if [ -x "$SWITCH_AUDIO" ]; then
    local old_audio
    old_audio="$(cat "$PROFILES/audio.device" 2>/dev/null)"
    if [ -n "$old_audio" ]; then
      "$SWITCH_AUDIO" -s "$old_audio" >> "$LOG" 2>&1 || true
      log "Restored audio output device to: $old_audio"
      rm -f "$PROFILES/audio.device"
    fi
  fi
}

terminal_run(){
  local title="$1"
  local cmd="$2"
  local temp_script="/tmp/dexcast_cmd.zsh"
  
  cat > "$temp_script" <<EOF
#!/bin/zsh
echo "=== $title ==="
echo
$cmd
echo
echo "=== Done. Press Enter or close this window to exit. ==="
read -r
EOF
  chmod +x "$temp_script"
  
  osascript <<OSA 2>/dev/null
tell application "Terminal"
  activate
  do script "$temp_script"
end tell
OSA
  if [ $? -ne 0 ]; then
    log "AppleScript Terminal control failed (likely privacy block). Falling back to open -a Terminal."
    open -a Terminal "$temp_script"
  fi
}

case "${1:-}" in
  check-status)
    load_profile
    
    # 1. Ping Check
    if [ -n "$FIRE_IP" ]; then
      if ping -c 1 -t 1 "$FIRE_IP" >/dev/null 2>&1; then
        echo "FIRE_REACHABLE:ok"
      else
        echo "FIRE_REACHABLE:fail"
      fi
    else
      echo "FIRE_REACHABLE:unconfigured"
    fi
    
    # 2. ADB State Check
    if [ -n "$FIRE_IP" ]; then
      "$ADB" connect "$FIRE_IP:5555" >/dev/null 2>&1
      DEV_STATE="$("$ADB" devices | grep "$FIRE_IP:5555" | awk '{print $2}')"
      if [ "$DEV_STATE" = "device" ]; then
        echo "ADB_AUTHORIZED:ok"
      elif [ "$DEV_STATE" = "unauthorized" ]; then
        echo "ADB_AUTHORIZED:unauthorized"
      else
        echo "ADB_AUTHORIZED:disconnected"
      fi
    else
      echo "ADB_AUTHORIZED:unconfigured"
    fi
    
    # 3. Moonlight Check
    if [ -n "$FIRE_IP" ] && [ "$DEV_STATE" = "device" ]; then
      PKG="$("$ADB" -s "$FIRE_IP:5555" shell pm list packages 2>/dev/null | grep -iE 'limelight|moonlight' | head -n 1 | sed 's/package://;s/\r//')"
      if [ -n "$PKG" ]; then
        echo "MOONLIGHT_PRESENT:ok"
      else
        echo "MOONLIGHT_PRESENT:missing"
      fi
    else
      echo "MOONLIGHT_PRESENT:unknown"
    fi
    
    # 4. Sunshine Check
    if [ -n "$SUNSHINE" ] && [ -f "$SUNSHINE" ]; then
      if pgrep -x sunshine >/dev/null; then
        echo "SUNSHINE_RUNNING:ok"
      else
        echo "SUNSHINE_RUNNING:installed_stopped"
      fi
    else
      echo "SUNSHINE_RUNNING:missing"
    fi
    
    # 5. Active Stream check
    if netstat -an | grep -E '[\.:](47998|47999|48010)\b' | grep -q 'ESTABLISHED'; then
      echo "STREAM_ACTIVE:ok"
    else
      echo "STREAM_ACTIVE:idle"
    fi

    # 6. Android USB Check
    if "$ADB" devices | grep -v 'List of' | grep -v '5555' | grep -q 'device'; then
      echo "ANDROID_USB:ok"
    else
      echo "ANDROID_USB:missing"
    fi
    
    # 7. Profile info
    echo "PROFILE_NAME:${PROFILE:-default}"
    echo "FIRE_IP:${FIRE_IP:-Not set}"
    echo "ANDROID_IP:${ANDROID_IP:-Not set}"
    echo "DISPLAY_MODE:${DISPLAY_MODE:-Choose in Sunshine}"
    ;;

  setup)
    PROFILE="$(osascript -e 'text returned of (display dialog "Enter profile name:" default answer "default" buttons {"Cancel","Save"} default button "Save" with title "DexCast Setup")')" || exit 0
    FIRE_IP="$(osascript -e 'text returned of (display dialog "Enter Fire Stick IP address:" default answer "10.0.0.115" buttons {"Cancel","Save"} default button "Save" with title "DexCast Setup")')" || exit 0
    ANDROID_IP="$(osascript -e 'text returned of (display dialog "Enter Android Wi-Fi ADB IP (optional, press Skip to omit):" default answer "" buttons {"Skip","Save"} default button "Save" with title "DexCast Setup")')" || ANDROID_IP=""
    DISPLAY_MODE="$(osascript -e 'choose from list {"MacBook display","External display","Both displays","Choose in Sunshine"} with title "DexCast Setup" with prompt "Which screen do you want to cast?" default items {"Choose in Sunshine"}')" || DISPLAY_MODE="Choose in Sunshine"
    
    echo "$PROFILE" > "$ACTIVE"
    cat > "$PROFILES/$PROFILE.env" <<CFG
FIRE_IP="$FIRE_IP"
ANDROID_IP="$ANDROID_IP"
DISPLAY_MODE="$DISPLAY_MODE"
CFG
    log "Profile '$PROFILE' updated: FIRE_IP='$FIRE_IP', ANDROID_IP='$ANDROID_IP', DISPLAY_MODE='$DISPLAY_MODE'"
    ;;

  install)
    log "Starting installation of tools..."
    terminal_run "DexCast Dependencies Installer" "
echo 'Tapping lizardbyte/homebrew...';
'$BREW' tap lizardbyte/homebrew;
echo 'Trusting lizardbyte/homebrew...';
'$BREW' trust lizardbyte/homebrew || true;
echo 'Installing tools: adb, scrcpy, localsend, kdeconnect, sunshine...';
'$BREW' install android-platform-tools scrcpy localsend kdeconnect lizardbyte/homebrew/sunshine;
echo 'Setting up Sunshine background service...';
'$BREW' services start lizardbyte/homebrew/sunshine || true;
"
    ;;

  authorize-fire)
    load_profile
    if [ -z "$FIRE_IP" ]; then
      osascript -e 'display dialog "Please configure your profile first." buttons {"OK"} with title "DexCast"'
      exit 1
    fi
    log "Authorizing Fire Stick at $FIRE_IP (Direct Connection)..."
    
    # C10/C16: no global kill-server here (it would drop every other ADB device and tool on this Mac).
    # "Reset ADB" stays available as a deliberate action.
    "$ADB" start-server >> "$LOG" 2>&1
    CONN_OUT="$("$ADB" connect "$FIRE_IP:5555" 2>&1)"
    log "Direct ADB connect: $CONN_OUT"
    DEV_OUT="$("$ADB" devices 2>&1)"
    log "Direct ADB devices: $DEV_OUT"
    
    osascript -e 'display dialog "ADB connection request sent to the TV!\n\nLook at the TV screen now.\n\nChoose \"Always allow from this computer\" and then click Allow.\n\nAfter allowing it, you can proceed to the next step." buttons {"OK"} default button "OK" with title "DexCast"'
    ;;

  sunshine)
    load_profile
    log "Launching Sunshine stream server..."
    if ! pgrep -x sunshine >/dev/null; then
      # Disable brew launchd daemon to avoid screen capture blocks
      "$BREW" services stop lizardbyte/homebrew/sunshine >/dev/null 2>&1 || true
      
      # Determine display override parameter
      local disp_id=""
      if [ "$DISPLAY_MODE" = "MacBook display" ] || [ "$DISPLAY_MODE" = "1" ]; then
        disp_id=""
        log "Routing stream to default display (Desktop)"
      elif [ "$DISPLAY_MODE" = "External display" ] || [ "$DISPLAY_MODE" = "2" ]; then
        disp_id="2"
        log "Routing stream to External Display (ID 2)"
      elif [[ "$DISPLAY_MODE" =~ ^[0-9]+$ ]]; then
        disp_id="$DISPLAY_MODE"
        log "Routing stream to Custom Display ID ($DISPLAY_MODE)"
      fi
      
      # Update apps.json with selected display output index using jq
      local apps_json="$HOME/.config/sunshine/apps.json"
      if [ -f "$apps_json" ]; then
        if [ -n "$disp_id" ]; then
          log "Configuring Sunshine to capture output display ID: $disp_id"
          /opt/homebrew/bin/jq ".apps |= map(if .name == \"Desktop\" then .output = $disp_id else . end)" "$apps_json" > "$apps_json.tmp" && mv "$apps_json.tmp" "$apps_json"
        else
          log "Resetting Sunshine to capture default primary display"
          /opt/homebrew/bin/jq ".apps |= map(if .name == \"Desktop\" then del(.output) else . end)" "$apps_json" > "$apps_json.tmp" && mv "$apps_json.tmp" "$apps_json"
        fi
      fi
      
      # Launch via .app bundle so macOS correctly attributes Screen Recording permission
      if [ -d "$SUNSHINE_APP" ]; then
        open -a "$SUNSHINE_APP" >> "$LOG" 2>&1
      else
        "$SUNSHINE" >> "$LOG" 2>&1 &
      fi
      log "Sunshine process started directly in user session"
      osascript -e 'display dialog "Sunshine has been started directly in your user session!" buttons {"OK"} default button "OK" with title "DexCast"'
    else
      log "Sunshine is already running"
      osascript -e 'display dialog "Sunshine is already running in the background!" buttons {"OK"} default button "OK" with title "DexCast"'
    fi
    ;;

  moonlight)
    load_profile
    if [ -z "$FIRE_IP" ]; then
      log "Moonlight launch failed: Fire Stick IP is not configured."
      osascript -e 'display dialog "Fire Stick IP is not configured. Please run Setup." buttons {"OK"} with title "DexCast"'
      exit 1
    fi
    log "Waking up Fire Stick at $FIRE_IP and launching Moonlight..."
    
    # Try connecting and wait for device to be online (up to 5 retries)
    local retries=5
    local DEV_STATE=""
    while [ $retries -gt 0 ]; do
      CONN_OUT="$("$ADB" connect "$FIRE_IP:5555" 2>&1)"
      log "ADB connect retry $((6 - retries)): $CONN_OUT"
      DEV_STATE="$("$ADB" devices | grep "$FIRE_IP:5555" | awk '{print $2}')"
      if [ "$DEV_STATE" = "device" ] || [ "$DEV_STATE" = "unauthorized" ]; then
        break
      fi
      log "Device is in state '$DEV_STATE', retrying in 1s..."
      sleep 1
      retries=$((retries - 1))
    done
    
    if [ "$DEV_STATE" = "unauthorized" ]; then
      log "ADB connection unauthorized. Displaying dialog."
      osascript -e 'display dialog "Fire Stick ADB connection is unauthorized.\n\nLook at the TV screen and choose \"Always allow from this computer\", then \"Allow\".\nThen try again." buttons {"OK"} with title "DexCast"'
      exit 1
    elif [ "$DEV_STATE" = "offline" ]; then
      log "Fire Stick is offline."
      osascript -e 'display dialog "Fire Stick ADB connection is offline.\n\nTry toggling ADB Debugging OFF and then ON in Fire Stick Settings → My Fire TV → Developer Options.\nThen try again." buttons {"OK"} with title "DexCast"'
      exit 1
    elif [ -z "$DEV_STATE" ]; then
      log "Fire Stick not connected. Testing ping."
      if ! ping -c 1 -t 1 "$FIRE_IP" >/dev/null 2>&1; then
        osascript -e "display dialog \"I can't reach the Fire Stick at $FIRE_IP. Recheck Fire Stick Settings → Network.\" buttons {\"OK\"} with title \"DexCast\""
        exit 1
      fi
      osascript -e 'display dialog "Fire Stick is reachable but ADB did not answer. Ensure ADB Debugging is enabled on the Fire Stick." buttons {"OK"} with title "DexCast"'
      exit 1
    fi
    
    # Wake up stick
    "$ADB" -s "$FIRE_IP:5555" shell input keyevent KEYCODE_WAKEUP >> "$LOG" 2>&1
    "$ADB" -s "$FIRE_IP:5555" shell input keyevent KEYCODE_HOME >> "$LOG" 2>&1
    
    # Find Moonlight package
    PKG="$("$ADB" -s "$FIRE_IP:5555" shell pm list packages 2>>"$LOG" | grep -iE 'limelight|moonlight' | head -n 1 | sed 's/package://;s/\r//')"
    if [ -n "$PKG" ]; then
      log "Found Moonlight package: $PKG. Launching..."
      "$ADB" -s "$FIRE_IP:5555" shell monkey -p "$PKG" 1 >> "$LOG" 2>&1
    else
      log "Moonlight is not installed on the Fire Stick."
      osascript -e 'display dialog "Moonlight was not found on the Fire Stick.\n\nOn the Fire Stick, search for \"Moonlight Game Streaming\" and install it first." buttons {"OK"} with title "DexCast"'
      exit 1
    fi
    ;;

  mac-fire)
    log "Sit With Dexter: MacBook -> Fire Stick triggered"
    route_audio_start
    "$0" sunshine
    "$0" moonlight
    ;;

  android-usb-fire)
    log "Sit With Dexter: Android USB Mirror triggered"
    "$0" sunshine
    "$0" moonlight
    local usb_serial
    usb_serial="$("$ADB" devices | grep -v 'List of' | grep -v '5555' | grep 'device' | awk '{print $1}' | head -n 1)"
    if [ -n "$usb_serial" ]; then
      log "Spawning scrcpy via USB targeting serial $usb_serial..."
      "$SCRCPY" -s "$usb_serial" --stay-awake --turn-screen-off >> "$LOG" 2>&1 &
    else
      log "Fallback: spawning scrcpy targeting USB device..."
      "$SCRCPY" -d --stay-awake --turn-screen-off >> "$LOG" 2>&1 &
    fi
    SCRCPY_PID=$!
    echo $SCRCPY_PID > "$PROFILES/scrcpy.pid"
    log "scrcpy spawned with PID $SCRCPY_PID"
    ;;

  android-wifi-fire)
    load_profile
    if [ -z "$ANDROID_IP" ]; then
      osascript -e 'display dialog "Android IP is not configured in this profile." buttons {"OK"} with title "DexCast"'
      exit 1
    fi
    log "Sit With Dexter: Android Wi-Fi Mirror triggered to $ANDROID_IP"
    "$0" sunshine
    "$0" moonlight
    log "Connecting ADB to Android at $ANDROID_IP..."
    "$ADB" connect "$ANDROID_IP:5555" >> "$LOG" 2>&1
    log "Spawning scrcpy via TCP/IP targeting serial $ANDROID_IP:5555..."
    "$SCRCPY" -s "$ANDROID_IP:5555" --stay-awake >> "$LOG" 2>&1 &
    SCRCPY_PID=$!
    echo $SCRCPY_PID > "$PROFILES/scrcpy.pid"
    log "scrcpy spawned with PID $SCRCPY_PID"
    ;;

  stop-mirrors)
    log "Stopping mirroring sessions..."
    # C16: stop only the scrcpy DexCast started (its saved PID, checked to still be scrcpy). Other scrcpy
    # sessions on this Mac are left alone.
    PID="$(cat "$PROFILES/scrcpy.pid" 2>/dev/null)"
    if [ -n "$PID" ] && kill -0 "$PID" 2>/dev/null && ps -p "$PID" -o comm= 2>/dev/null | grep -q scrcpy; then
      kill "$PID" 2>/dev/null || true
      log "Stopped DexCast's scrcpy (PID $PID)"
    else
      log "No scrcpy started by DexCast is running; other scrcpy sessions were left alone"
    fi
    rm -f "$PROFILES/scrcpy.pid"
    ;;

  stop-sunshine)
    log "Stopping Sunshine stream server..."
    route_audio_stop
    # Exact process name only (a pattern match could hit unrelated processes mentioning "sunshine").
    pkill -x sunshine 2>/dev/null || true
    "$BREW" services stop lizardbyte/homebrew/sunshine >/dev/null 2>&1 || true
    log "Sunshine stopped"
    ;;

  change-display)
    load_profile
    NEW_MODE="$2"
    if [ -n "$NEW_MODE" ]; then
      DISPLAY_MODE="$NEW_MODE"
      # Save to active profile
      cat > "$PROFILES/$PROFILE.env" <<CFG
FIRE_IP="$FIRE_IP"
ANDROID_IP="$ANDROID_IP"
DISPLAY_MODE="$DISPLAY_MODE"
CFG
      log "Display mode changed to '$DISPLAY_MODE' in profile '$PROFILE'"
      
      # If Sunshine is currently running, restart it to apply changes!
      if pgrep -x sunshine >/dev/null; then
        pkill -x sunshine 2>/dev/null || true
        sleep 1
        
        local disp_id=""
        if [ "$DISPLAY_MODE" = "MacBook display" ] || [ "$DISPLAY_MODE" = "1" ]; then
          disp_id=""
        elif [ "$DISPLAY_MODE" = "External display" ] || [ "$DISPLAY_MODE" = "2" ]; then
          disp_id="2"
        elif [[ "$DISPLAY_MODE" =~ ^[0-9]+$ ]]; then
          disp_id="$DISPLAY_MODE"
        fi
        
        # Update apps.json with selected display output index using jq
        local apps_json="$HOME/.config/sunshine/apps.json"
        if [ -f "$apps_json" ]; then
          if [ -n "$disp_id" ]; then
            log "Configuring Sunshine to capture output display ID: $disp_id"
            /opt/homebrew/bin/jq ".apps |= map(if .name == \"Desktop\" then .output = $disp_id else . end)" "$apps_json" > "$apps_json.tmp" && mv "$apps_json.tmp" "$apps_json"
          else
            log "Resetting Sunshine to capture default primary display"
            /opt/homebrew/bin/jq ".apps |= map(if .name == \"Desktop\" then del(.output) else . end)" "$apps_json" > "$apps_json.tmp" && mv "$apps_json.tmp" "$apps_json"
          fi
        fi
        
        if [ -d "$SUNSHINE_APP" ]; then
          open -a "$SUNSHINE_APP" >> "$LOG" 2>&1
        else
          "$SUNSHINE" >> "$LOG" 2>&1 &
        fi
        log "Sunshine restarted with display '$DISPLAY_MODE'"
      fi
    fi
    ;;

  doctor)
    load_profile
    {
      echo "=============================================="
      echo "=== DexCast DOCTOR REPORT $(date) ==="
      echo "=============================================="
      echo "Active Profile: ${PROFILE:-default}"
      echo "Fire Stick IP: ${FIRE_IP:-Not set}"
      echo "Android IP: ${ANDROID_IP:-Not set}"
      echo "Display Mode: ${DISPLAY_MODE:-Not set}"
      echo "----------------------------------------------"
      echo "Brew Path: $BREW"
      [ -f "$BREW" ] && "$BREW" --version | head -n 1 || echo "Brew not found"
      echo "ADB Path: $ADB"
      [ -f "$ADB" ] && "$ADB" version | head -n 2 || echo "ADB not found"
      echo "scrcpy Path: $SCRCPY"
      [ -f "$SCRCPY" ] && "$SCRCPY" --version | head -n 1 || echo "scrcpy not found"
      echo "Sunshine Path: $SUNSHINE"
      [ -f "$SUNSHINE" ] && echo "Sunshine binary exists" || echo "Sunshine binary not found"
      echo "----------------------------------------------"
      echo "Running processes:"
      pgrep -fl sunshine || echo "Sunshine process is NOT running"
      pgrep -fl scrcpy || echo "scrcpy process is NOT running"
      echo "----------------------------------------------"
      echo "Network Reachability:"
      if [ -n "$FIRE_IP" ]; then
        ping -c 3 -W 1000 "$FIRE_IP" 2>&1
        echo "ADB Device State:"
        "$ADB" connect "$FIRE_IP:5555" 2>&1
        "$ADB" devices | grep "$FIRE_IP:5555"
        echo "Moonlight Package Check:"
        "$ADB" -s "$FIRE_IP:5555" shell pm list packages | grep -iE 'limelight|moonlight' 2>&1
      else
        echo "Fire Stick IP is not configured."
      fi
      echo "=============================================="
    } >> "$LOG" 2>&1
    open "$LOG"
    ;;

  log)
    open "$LOG"
    ;;

  webui)
    open "https://localhost:47990"
    ;;

  displays)
    open "x-apple.systempreferences:com.apple.preference.displays"
    ;;

  reset-adb)
    log "Resetting ADB server..."
    "$ADB" kill-server >> "$LOG" 2>&1
    "$ADB" start-server >> "$LOG" 2>&1
    log "ADB server reset complete"
    ;;

  uninstall)
    log "Uninstalling DexCast app artifacts..."
    "$0" stop-mirrors
    rm -rf "$ROOT/profiles" "$ROOT/assets" "$ROOT/src" "$ROOT/bin" "$ROOT/scripts" "$ROOT/README.md"
    rm -rf "$HOME/Desktop/DexCast.app" "$ROOT/DexCast.app"
    log "DexCast uninstalled successfully."
    ;;
esac
