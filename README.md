# DexCast 🐾

> **Primary flow:** “Cast to Tablet”: mirror the MacBook screen *or* the external monitor to the Galaxy Tab S9 Ultra, switch between them instantly, or show both side by side.
> **New (v0.2): Tablet → Mac.** Show the tablet's screen in a window on the Mac and control it with the mouse and keyboard.
> **Purpose:** Less fiddling, more time sitting with Dexter, your aging tricolor Phalène dog.

DexCast is a native macOS SwiftUI app. Its main job is now the **Tablet Mirror**: a custom low-latency engine (ScreenCaptureKit + VideoToolbox HEVC on the Mac, MediaCodec low-latency decoding on Android) that sends either of the Mac's two screens to the **DexCast Tablet** Android app over Wi-Fi or USB. It does not use Sunshine, Moonlight or the Fire Stick.

> ⚠️ **Untested on real hardware.** The code builds and its protocol is unit-tested, but nobody has run it on the real Mac and tablet yet. Latency numbers in [tablet/DESIGN.md](tablet/DESIGN.md) are estimates.

### Dex Facade — live Effects & Overlays

The Webcam Mixer has an optional, native Dex Facade effect: face-safe animated CRT panels, guided cue stages, a local PNG, pause and immediate hide. It uses the existing mixer output and does not need OBS or another camera service. [Setup and verification contract](docs/DEX-FACADE-INTEGRATION.md).

### Android device compatibility

DexCast uses one Android app for supported phones and tablets. Its current Android build targets API 35 and has a minimum SDK of 26 (Android 8.0); screen dimensions are negotiated at runtime, and the sender selects a supported HEVC or H.264 encoder. The Samsung Galaxy Tab S6 Wi-Fi (SM-T860, Snapdragon 855, 2560 × 1600) meets the documented platform and device-class requirements and is expected to use the existing screen-share, receive, and remote-control paths. Camera sharing depends on Android camera permission and available camera hardware. **SM-T860 physical installation and operation have not been verified.**

The older Fire Stick casting (ADB + Sunshine + Moonlight) is still in the app under **Fire Stick (legacy)**, unchanged, just no longer the default.

---

## Cast to Tablet: setup

You need: the MacBook Air and the tablet on the **same Wi-Fi** (5 GHz if you can), or a USB-C cable.

### On the Mac (one command at a time in Terminal)

1. Go to the DexCast folder:
   ```
   cd ~/DexCast
   ```
2. Check for unsaved local changes (if this lists modified files, stop and commit or stash them first, so nothing is lost):
   ```
   git status --short
   ```
3. Get the latest code (the tablet mirror is on `main`):
   ```
   git checkout main
   ```
   ```
   git pull
   ```
4. Build the app (this also builds the tablet engine, `dexcast-tablet-host`):
   ```
   zsh scripts/build.zsh
   ```
5. Open it:
   ```
   open ~/DexCast/DexCast.app
   ```
6. Click **🐾 Cast to Tablet** (or **Start Tablet Mirror**). The first time, macOS asks for **Screen Recording** permission: open **System Settings → Privacy & Security → Screen & System Audio Recording**, turn on **DexCast**, then quit and reopen DexCast and click Start again. Because DexCast is signed ad hoc, macOS may ask again after each rebuild.
7. If macOS asks whether DexCast may find devices on your local network or accept incoming connections, click **Allow**.
8. Note the **6-digit pairing code** DexCast shows.

### On the tablet (sideload the APK)

The APK is built by GitHub Actions: open the PR's **Checks → Tablet mirror** run and download the **DexCastTablet-debug-apk** artifact (a zip containing `app-debug.apk`).

Easiest install, from the Mac with the tablet plugged in by USB:
1. On the tablet: **Settings → About tablet → Software information**, tap **Build number** 7 times, then **Settings → Developer options → USB debugging** on.
2. On the Mac, unzip the download:
   ```
   cd ~/Downloads && unzip -o DexCastTablet-debug-apk.zip
   ```
3. Install it:
   ```
   adb install -r ~/Downloads/app-debug.apk
   ```
4. On the tablet, tap **Allow** if it asks to trust this computer, then open **DexCast Tablet**.

Without a cable: copy `app-debug.apk` to the tablet (Quick Share, Google Drive…), open it in **My Files**, and allow **Install unknown apps** for My Files when Android asks.

### Connect
1. In DexCast Tablet, tap your Mac under **Macs found on this Wi-Fi** (or type the Mac's IP), enter the pairing code, tap **Connect**.
2. While mirroring: **swipe left/right** = the other screen · **double-tap** = both screens · **tap** = buttons (MacBook screen / External monitor / Both / Stats / Disconnect). The green overlay shows encode, network, decode and switch times.

### Optional: USB cable (lowest jitter)
1. Plug the tablet into the Mac with USB debugging on.
2. In DexCast on the Mac, click **Use USB cable (adb reverse)**. (Same as running `adb reverse tcp:47100 tcp:47100` and `adb reverse tcp:47101 tcp:47101`.)
3. In the tablet app, tick **USB cable** and tap **Connect**.
4. If the cable isn't plugged in (or adb reverse isn't on), the tablet says **USB not found, trying Wi-Fi…** after about 1.5 seconds and connects over Wi-Fi instead (the typed address, or the one Mac it found). You can leave **USB cable** ticked.

### Run the engine without the app (for testing)
```
~/DexCast/DexCast.app/Contents/MacOS/dexcast-tablet-host --help
```

## Tablet → Mac: view and control the tablet from the Mac

> ⚠️ **Untested on real hardware** (v0.2). Builds and unit/loopback tests pass in CI.

In DexCast's **Tablet** tab, switch the toggle at the top to **Tablet → Mac**.

### Get the Mac app without Xcode (CI build)
1. Download **DexCast-macOS-adhoc-signed** from the PR's **Checks → Tablet mirror** run, then unzip it:
   ```
   cd ~/Downloads && unzip -o DexCast-macOS-adhoc-signed.zip && unzip -o DexCast-macOS-adhoc.zip
   ```
2. Clear the download quarantine so macOS will open the ad-hoc-signed app:
   ```
   xattr -dr com.apple.quarantine ~/Downloads/DexCast.app
   ```
3. Quit any running DexCast, then move the new app in place of the old one:
   ```
   rm -rf ~/DexCast/DexCast.app && mv ~/Downloads/DexCast.app ~/DexCast/DexCast.app
   ```
4. Because the signature changed, reset the old Screen Recording grant (only needed for Mac → Tablet):
   ```
   tccutil reset ScreenCapture local.andrew.dexcast
   ```
5. Open it:
   ```
   open ~/DexCast/DexCast.app
   ```

### On the tablet (one-time)
1. Install the new APK (same steps as above; v0.2 installs over v0.1).
2. Open **DexCast Tablet** → **Tablet → Mac: share this tablet's screen to the Mac**.
3. Turn on input control: **Open Accessibility settings** → **Installed apps → DexCast input → On → Allow**.
   If the switch is greyed out ("Restricted setting", Android blocks sideloaded apps by default): tap **Open App info** → **⋮** (top right) → **Allow restricted settings**, confirm, then turn the switch on.

### First time (pair once)
1. On the tablet, tap **Start sharing**. When Android asks what to share, choose **Entire screen** (not "A single app"), then **Start**.
2. The tablet shows a **6-digit code**.
3. On the Mac: DexCast → **Tablet** → **Tablet → Mac** → type the code → **View Tablet**. A **DexCast Viewer** window should open. Click **Allow** if macOS asks about the local network (the viewer is a helper app, `local.andrew.dexcast.viewer`, so it may ask once even if DexCast already has permission). If no window appears, the log under the button shows why.
4. That's the only time you type a code or an IP. Both sides remember the tablet (last IP and Bonjour name included).

### Each time after that
1. On the tablet, tap **Start sharing**. If sharing was already left running, skip this. Android 14+ will ask for screen capture again only if capture ended (the app was killed, you tapped Stop, or the system tore it down). DexCast cannot skip that dialog.
2. On the Mac, press **View Tablet**. Nothing else.
3. In the window: **click = tap**, **drag = swipe** (shows on the tablet when you release), **scroll/two-finger trackpad = scroll**, **typing** goes into the focused text field, **Backspace/Enter** work, **Esc or right-click = Back**, **⌘⇧H = Home**, **⌘⇧R = Recent apps**. The title bar shows fps, Mbps and round-trip time.
4. Stop from the tablet (**Stop sharing**, or the notification's **Stop**) or by closing the Mac window. **Forget this tablet** / **Forget this Mac** clears the stored pairing on that side.
5. **Send clipboard to the Mac:** while the Mac is viewing, the phone's DexCast notification has **Send clipboard**. Copy something in any app on the phone, tap it, and it lands on the Mac clipboard (a deliberate send, so it works even with automatic clipboard sharing off).
6. **Phone notifications on the Mac:** turn on **Phone and tablet → Phone notifications** in DexCast on the phone (and Android's Notification access). While the Mac is viewing the phone, a bell with a count appears in the View window's title bar. Click it to read them, **Dismiss** them (they clear on the phone too) or **Reply…** to messages that allow it. Muted apps stay on the phone.

From Terminal instead of the app:
```
~/DexCast/DexCast.app/Contents/MacOS/dexcast-tablet-host view --pair-code 123456 --host 192.168.1.50
```

---

## One-tap routines (Shortcuts, desktop buttons)

DexCast opens `dexcast://routine/<name>` links and runs that routine, the same as pressing **Run** on the Home tab:

- `dexcast://routine/sit-with-dexter`: cast this Mac's screen to the trusted tablet
- `dexcast://routine/prepare-my-call`: start the webcam mix, open the mixer, check the call gets a live picture
- `dexcast://routine/tablet-remote-deck`: start the webcam mix and check it is live
- `dexcast://routine/phone-demonstration`: only while a phone is found

Saved routines work too: **Copy Link** next to a routine copies its link. Try one from Terminal with `open dexcast://routine/sit-with-dexter`, or add an **Open URLs** action in Apple Shortcuts. Unknown or malformed links are ignored and noted in `~/Library/Logs/dexcast.log`. Routines never record or share anything by themselves.

---

## Webcam Mixer and viewer: everyday controls

The Webcam Mixer is the only thing that sends to OBS Virtual Camera. In **Studio Mode** (⇧⌘S) you edit a draft; the call
sees nothing until **Go Live** (⇧⌘↩). Editing marks (grips, guides, tally labels, the magnifier) never appear in the call.

| Webcam Mixer | Shortcut |
|---|---|
| Privacy: hide every camera | ⇧⌘P |
| Be Right Back card | ⌥⌘B |
| Studio Mode / Go Live | ⇧⌘S / ⇧⌘↩ |
| Recall previous scene | ⌥⌘Z |
| Director workspace (draft and program side by side) | ⌃⌘D |
| Program monitor (what the call sees) | ⌃⌘P |
| Record program and cameras / add marker / named marker | ⌃⌘R / ⌃⌘M / ⌃⇧⌘M |
| Magnify editor / reduce / fit (preview only) | ⌃⌘= / ⌃⌘- / ⌃⌘0 |
| Make main / on air | ⌥⌘M |
| Lock or unlock tile | ⌥⌘L |
| Position and size… | ⌥⌘P |
| Flip diagonal (was ⌥⌘D, which is DexCast's global hotkey) | ⌥⌘F |
| Compact mode | ⌥⌘C |
| Inspect selected camera (local only) | ⌥⌘I |
| Command palette / keyboard shortcuts editor | ⇧⌘K / ⌥⌘K |
| Check readiness | ⇧⌘R |

Other mixer menus: **Window ▸ Devices…** (each camera's roles and pairing; Forget Pairing asks first and affects one
device), tile menu **▸ Stream Quality** (Automatic sends less for small or hidden tiles), tile menu **▸ Auto Framing**
(opt-in, detects a person on this Mac only), **Help ▸ Test Microphone…** (local check, nothing saved),
**Help ▸ Reset Some Settings…** (choose which groups; scenes, pairings and recordings are never touched) and
**Help ▸ Save Diagnostic Report…** (saved only where you choose; never uploaded).

| DexCast Viewer | Shortcut |
|---|---|
| Switch between View Only and control | ⌃⌘I |
| Fit to screen / actual size | ⌘0 / ⌘1 |
| Transfers (cancel, retry, show in Finder) | ⌥⌘T |
| Send Mac clipboard now (per-device clipboard directions start off) | ⌥⌘V |
| Start or stop recording / add marker / named marker | ⌥⌘R / ⌥⌘M / ⌥⇧⌘M |
| Mute the tablet's sound on this Mac (or hold **Hold to Mute**) | ⌥⌘U |

### Use a phone's or tablet's microphone in a call

1. On the phone/tablet: DexCast → Camera, start the camera, and turn on **Send microphone to the Mac**
   (off by default; Android asks for the microphone the first time). The screen shows **● MIC ON** while it sends,
   and the notification has **Mute mic**.
2. On the Mac, one time: install a free loopback audio device such as **BlackHole 2ch**. DexCast doesn't install
   audio drivers itself.
3. In the Webcam Mixer, open that camera's tile menu: **Use This Device's Microphone**, then
   **Send Microphone To ▸ BlackHole 2ch**.
4. In Zoom, Brave Talk or Jitsi, choose **BlackHole 2ch** as the microphone.

One device's microphone at a time. Privacy (⇧⌘P) and Rehearsal silence it. Sending it to speakers only lets you hear it
on the Mac; the call can't use it that way. Mixer recordings stay video only.

Not verified on real hardware yet: see `docs/confidence-release/LEDGER.md` for what is tested and what is not.

## Fire Stick (legacy)

### Quick Start

1. **Launch the App**:
   Run the compiled application located at `~/Desktop/DexCast.app` or `~/DexCast/DexCast.app`.
2. **Dashboard Controls**:
   - Click the large orange **🐾 Sit With Dexter** button to connect ADB, wake up the Fire Stick, open Moonlight on TV, and start the Sunshine streaming host on your Mac.
   - Use the **Quick Cast** sidebar to run Android USB or Wi-Fi mirrors via `scrcpy`.
   - Monitor status cards to verify device connections and active systems.

---

## First-Time Setup Wizard

The app includes a step-by-step Setup Wizard to configure and authorize your environment without manual script editing:

1. **Step 1 (Story)**: Welcome and purpose.
2. **Step 2 (Install)**: Run dependencies installer. Downloads `adb`, `scrcpy`, `localsend`, `kdeconnect`, and `sunshine` via Homebrew.
3. **Step 3 (Profile)**: Input profile name, Fire Stick IP (`10.0.0.115`), and optional Android IP.
4. **Step 4 (Developer Options)**: Enable developer settings on the Fire Stick (Settings → My Fire TV → About → Click device name 7 times; then go to Developer Options and turn ADB Debugging ON).
5. **Step 5 (Moonlight)**: Search and install "Moonlight Game Streaming" from the Fire Stick App Store.
6. **Step 6 (Authorize ADB)**: Runs connection. Look at your TV, check **Always allow from this computer**, and click Allow.
7. **Step 7 (Sunshine)**: Start the Sunshine streaming host.
8. **Step 8 (Displays)**: Open macOS Display settings to choose resolution and layout.
9. **Step 9 (Diagnostics)**: Run the DexCast Doctor to verify all gates.
10. **Step 10 (Launch)**: Test your first cast!

---

## Troubleshooting & Key Concepts

### What does "ADB Unauthorized" mean?
It means the Fire Stick has blocked connection requests from your MacBook because the cryptographic key pair has not been trusted yet. 
- **Fix**: Click **Authorize Fire Stick** (Step 6 or sidebar), watch the TV screen, and choose **Always allow from this computer**, then **Allow**. If it remains unauthorized, click **Reset ADB** in the sidebar.

### How to update the Fire Stick IP?
If the Fire Stick IP changes due to DHCP renewals:
1. Go to the Fire Stick: Settings → My Fire TV → About → Network. Write down the new IP.
2. In DexCast, go to **Setup Profile** (Step 3 or sidebar) and save the new IP.
3. The dashboard will automatically update and attempt connection.

### Dual-Monitor Notes
DexCast guides display routing, but **Sunshine** manages the video capture source:
- Click **macOS Displays** to adjust screen layouts.
- Click **Sunshine Web UI** (`https://localhost:47990`) to log into your Sunshine server settings, navigate to Configuration → Audio/Video, and select the target display index for screen capture.

---

## Developer Scripts

Located in the `scripts/` directory:
- **`scripts/build.zsh`**: Compiles `src/*.swift`, builds the tablet engine (`tablet/host`), structures the `.app` bundle, links visual Dexter state assets, and applies codesigning. `DEXCAST_ROOT` overrides the checkout path and `DEXCAST_SKIP_DESKTOP=1` skips the Desktop copy (CI uses both).
- **`tablet/`**: the tablet engine: [design](tablet/DESIGN.md), [protocol](tablet/PROTOCOL.md), Swift package in `tablet/host` (`swift test` runs the protocol tests).
- **`android/`**: the DexCast Tablet app (`./gradlew testDebugUnitTest assembleRelease`).
- **`scripts/doctor.zsh`**: Gathers environment diagnostics and writes them to the log.
- **`scripts/test.zsh`**: Performs script syntax validation (`zsh -n`) and checks app bundle structure integrity.
- **`tablet/tools/`**: Python loopback tools for testing the protocol without a Mac or tablet. Run them from the repo root:
  - `python3 -m unittest discover -s tablet/tests -p "test_protocol.py" -v`: protocol unit tests.
  - `python3 -m unittest discover -s tablet/tests -p "test_loopback_e2e.py" -v`: loopback end-to-end test (needs `ffmpeg` with libx265).
  - `python3 tablet/tools/loopback_streamer.py --pair-code 123456`: fake host that streams a test pattern to the Android app.
  - `python3 tablet/tools/loopback_client.py --pair-code 123456 --seconds 5`: reference client for the loopback streamer.

Logs are written with timestamps directly to `~/Library/Logs/dexcast.log`.
