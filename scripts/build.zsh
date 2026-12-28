#!/bin/zsh
# DexCast Build Automation Script
set -euo pipefail

# Repo root: DEXCAST_ROOT if set, otherwise the folder above this script (works wherever it is cloned).
ROOT="${DEXCAST_ROOT:-${0:A:h:h}}"
APP="$ROOT/DexCast.app"
MACOS="$APP/Contents/MacOS"
RES="$APP/Contents/Resources"
DESKTOP_APP="$HOME/Desktop/DexCast.app"

echo "=== Building DexCast macOS App ==="
# Match the bundle and Swift package minimum; swiftc otherwise defaults to the build machine OS.
MACOS_TARGET="$(uname -m)-apple-macosx13.0"

# 1. Clean previous build if any
rm -rf "$APP"
mkdir -p "$MACOS" "$RES"

# 2. Compile SwiftUI App & C-bridge
echo "Compiling Objective-C display helper..."
clang -target "$MACOS_TARGET" -c -framework Foundation -framework CoreGraphics "$ROOT/src/dexcast-virtual-display.m" -o "$ROOT/src/dexcast-virtual-display.o"

echo "Compiling Swift source..."
# Confidence.swift is shared with the tablet host (unit tested there on Linux): output truth, readiness, lifecycle.
xcrun swiftc -target "$MACOS_TARGET" -parse-as-library "$ROOT"/src/*.swift "$ROOT/tablet/host/Sources/DexMirrorProtocol/Confidence.swift" "$ROOT/tablet/host/Sources/DexMirrorProtocol/Routines.swift" "$ROOT/tablet/host/Sources/DexMirrorProtocol/ReleaseUpdate.swift" "$ROOT/src/dexcast-virtual-display.o" -o "$MACOS/DexCast" -framework SwiftUI -framework AppKit -framework IOKit -framework Carbon -framework ServiceManagement

# 2b. Build the low-latency tablet mirror host (optional: failure doesn't affect Fire Stick casting)
if [ -f "$ROOT/tablet/host/Package.swift" ]; then
  echo "Building tablet mirror host..."
  if (cd "$ROOT/tablet/host" && xcrun swift build -c release --product dexcast-tablet-host); then
    # Keep a copy next to DexCast for `open .../MacOS/dexcast-tablet-host view …` from Terminal.
    # The viewer itself must not share DexCast's bundle id: launching a second AppKit binary
    # from the same .app makes NSApplication.shared attach to the already-running DexCast and
    # the "View Tablet" window never appears. So also wrap it as DexCastViewer.app.
    cp "$ROOT/tablet/host/.build/release/dexcast-tablet-host" "$MACOS/dexcast-tablet-host"
    chmod +x "$MACOS/dexcast-tablet-host"
    VIEWER_APP="$APP/Contents/Helpers/DexCastViewer.app"
    mkdir -p "$VIEWER_APP/Contents/MacOS"
    cp "$MACOS/dexcast-tablet-host" "$VIEWER_APP/Contents/MacOS/DexCastViewer"
    chmod +x "$VIEWER_APP/Contents/MacOS/DexCastViewer"
    # 0.9.2: the Viewer / Webcam Mixer shows the same Studio Lens icon as DexCast in the Dock.
    if [ -f "$ROOT/assets/AppIcon.icns" ]; then
      mkdir -p "$VIEWER_APP/Contents/Resources"
      cp "$ROOT/assets/AppIcon.icns" "$VIEWER_APP/Contents/Resources/AppIcon.icns"
    fi
    cat > "$VIEWER_APP/Contents/Info.plist" <<'VPLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key>
  <string>DexCast Viewer</string>
  <key>CFBundleDisplayName</key>
  <string>DexCast Viewer</string>
  <key>CFBundleIdentifier</key>
  <string>local.andrew.dexcast.viewer</string>
  <key>CFBundleVersion</key>
  <string>24</string>
  <key>CFBundleShortVersionString</key>
  <string>0.9.9</string>
  <key>CFBundleExecutable</key>
  <string>DexCastViewer</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>LSMinimumSystemVersion</key>
  <string>13.0</string>
  <key>LSUIElement</key>
  <false/>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSLocalNetworkUsageDescription</key>
  <string>DexCast Viewer connects to your tablet over your local network so you can see and control its screen.</string>
  <key>NSCameraUsageDescription</key>
  <string>The DexCast Webcam Mixer uses this Mac's camera as one of its inputs and sends the mix to your video calls.</string>
  <key>NSMicrophoneUsageDescription</key>
  <string>Test Microphone in the Webcam Mixer listens to your microphone only while the test window is open, to show its level and play a short check back to you. Nothing is sent or saved.</string>
  <key>NSBonjourServices</key>
  <array>
    <string>_dexshare._tcp</string>
    <string>_dexready._tcp</string>
  </array>
</dict>
</plist>
VPLIST
  else
    echo "⚠️ Tablet mirror host failed to build; the Fire Stick path is unaffected."
    if [ "${DEXCAST_REQUIRE_TABLET:-0}" = "1" ]; then exit 1; fi
  fi
fi

# 3. Copy Asset resources
echo "Copying asset resources..."
# Copy custom Dexter states if they exist
if [ -d "$ROOT/assets" ]; then
  # assets/raw holds the original source images; they are not used by the app, so keep them out of the bundle.
  find "$ROOT/assets" -name "*.png" -not -path "$ROOT/assets/raw/*" -exec cp {} "$RES/" \;
  if [ -f "$ROOT/assets/AppIcon.icns" ]; then
    cp "$ROOT/assets/AppIcon.icns" "$RES/AppIcon.icns"
  fi
fi

# 4. Generate Info.plist
echo "Generating Info.plist..."
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key>
  <string>DexCast</string>
  <key>CFBundleDisplayName</key>
  <string>DexCast</string>
  <key>CFBundleIdentifier</key>
  <string>local.andrew.dexcast</string>
  <key>CFBundleVersion</key>
  <string>24</string>
  <key>CFBundleShortVersionString</key>
  <string>0.9.9</string>
  <key>CFBundleExecutable</key>
  <string>DexCast</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>LSMinimumSystemVersion</key>
  <string>13.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSLocalNetworkUsageDescription</key>
  <string>DexCast streams screens between this Mac and your tablet over your local network.</string>
  <key>NSCameraUsageDescription</key>
  <string>The DexCast Webcam Mixer uses this Mac's camera as one of its inputs and sends the mix to your video calls.</string>
  <key>NSBonjourServices</key>
  <array>
    <string>_dexmirror._tcp</string>
    <string>_dexshare._tcp</string>
    <string>_dexready._tcp</string>
  </array>
  <key>CFBundleURLTypes</key>
  <array>
    <dict>
      <key>CFBundleURLName</key>
      <string>local.andrew.dexcast.routine</string>
      <key>CFBundleURLSchemes</key>
      <array>
        <string>dexcast</string>
      </array>
    </dict>
  </array>
</dict>
</plist>
PLIST

# 5. Apply Permissions
chmod +x "$MACOS/DexCast"
if [ -f "$ROOT/bin/dexcast-action.zsh" ]; then
  chmod +x "$ROOT/bin/dexcast-action.zsh"
fi

# 6. Apply Codesign (ad-hoc)
echo "Signing application bundle..."
# Sign the nested viewer first (its own bundle id), then the parent with --deep.
if [ -d "$APP/Contents/Helpers/DexCastViewer.app" ]; then
  codesign --force --sign - "$APP/Contents/Helpers/DexCastViewer.app"
fi
codesign --force --deep --sign - "$APP"

# 7. Copy to Desktop for ease of access (skip with DEXCAST_SKIP_DESKTOP=1, e.g. in CI)
if [ "${DEXCAST_SKIP_DESKTOP:-0}" != "1" ]; then
  echo "Deploying to Desktop..."
  rm -rf "$DESKTOP_APP"
  cp -R "$APP" "$DESKTOP_APP"
fi

echo "=== Build Completed Successfully! ==="
echo "App located at: $APP"
echo "Desktop copy at: $DESKTOP_APP"
