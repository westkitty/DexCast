import AppKit
import Combine
import Carbon
import ServiceManagement

class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem?
    private var statusWatch: AnyCancellable?
    
    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem?.button {
            button.image = NSImage(systemSymbolName: "pawprint.fill", accessibilityDescription: "DexCast")
        }
        setupMenu()
        // Q45: the icon says whether the call is actually receiving the mix (not just whether DexCast is open).
        statusWatch = WebcamMixerController.shared.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in DispatchQueue.main.async { self?.updateStatusIcon() } }
        updateStatusIcon()
        setupGlobalHotkey()
        // v5 menu bar mode: optionally no Dock icon, and Cast to Tablet ready at launch so the
        // tablet can wake-and-connect without anyone touching the Mac.
        MenuBarPrefs.applyDockIcon()
        // v8.5: the Webcam Mixer keeps "OBS Virtual Camera" fed (headless) with the user's mix or preset.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { _ = WebcamMixerController.shared }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { Task { @MainActor in AppUpdater.shared.checkForUpdates(interactive: false) } }
        if TabletMirrorController.shared.autoStart {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { TabletMirrorController.shared.start() }
        }
    }

    /// With no Dock icon, closing the last window must not quit: the menu bar item stays.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) { TabletMirrorController.shared.stop() }

    /// One-tap routines: dexcast://routine/<slug> from Shortcuts, a desktop button or a bookmark (scheme registered in Info.plist).
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls { openRoutineLink(url) }
    }

    private func openRoutineLink(_ url: URL) {
        let log = ChildStderrLog(label: "link")
        let runner = RoutineRunner.shared
        let routines = runner.library.all(phone: TabletViewers.shared.keys.first)
        guard let routine = RoutineLink.routine(for: url, in: routines) else {
            log.write("ignored \(url.absoluteString): not a known dexcast://routine/<name> link")
            return
        }
        // A moment for a cold launch to finish setting up the mixer and tablet controllers.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            if runner.busy {
                log.write("\(url.absoluteString): another routine is still running; \(routine.name) not started")
                NSSound.beep()
                return
            }
            log.write("\(url.absoluteString): running \(routine.name)")
            runner.start(routine)
        }
    }

    func setupMenu() {
        statusItem?.button?.target = self
        statusItem?.button?.action = #selector(openStatusMenu(_:))
    }

    @MainActor @objc private func openStatusMenu(_ sender: NSStatusBarButton) {
        let menu = NSMenu()
        rebuildMenu(menu)
        let anchor = NSPoint(x: sender.bounds.minX, y: sender.isFlipped ? sender.bounds.maxY : sender.bounds.minY)
        menu.popUp(positioning: nil, at: anchor, in: sender)
    }

    private func item(_ title: String, _ action: Selector, _ key: String = "", state: Bool? = nil, enabled: Bool = true) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.target = self
        if let s = state { i.state = s ? .on : .off }
        i.isEnabled = enabled
        return i
    }

    @MainActor private func rebuildMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.autoenablesItems = false
        addMixerSection(menu)
        let t = TabletMirrorController.shared
        let v = TabletViewerController.shared
        let header = NSMenuItem(title: t.running ? (t.clientName.isEmpty ? "Cast to Tablet: waiting for the tablet" : "Casting to \(t.clientName)") : "Cast to Tablet: off", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(item(t.running ? "Stop Cast to Tablet" : "🐾 Cast to Tablet", #selector(toggleTabletMirror), "t"))
        menu.addItem(item(v.running ? "Stop Viewing Tablet" : "View Tablet on Mac", #selector(toggleViewer), "v"))
        menu.addItem(item("Mirror", #selector(setMirror), state: !t.extend, enabled: t.castWindowID == nil))
        menu.addItem(item("Extend (tablet as second display)", #selector(setExtendMode), state: t.extend, enabled: t.castWindowID == nil))
        menu.addItem(item("Choose what to cast…", #selector(chooseCastWindow)))
        menu.addItem(item(t.recording ? "Stop Recording" : "Start Recording", #selector(toggleRecording), "r", enabled: t.running))
        menu.addItem(item("Show Recordings", #selector(showRecordings)))
        if !t.accessibilityGranted {
            menu.addItem(item("Allow Tablet Control (Accessibility)…", #selector(askAccessibility)))
        }
        menu.addItem(NSMenuItem.separator())
        menu.addItem(item("Launch at Login", #selector(toggleLoginItem), state: MenuBarPrefs.launchAtLogin))
        menu.addItem(item("Show Dock Icon", #selector(toggleDockIcon), state: MenuBarPrefs.showDockIcon))
        menu.addItem(item("Start Cast to Tablet When DexCast Opens", #selector(toggleAutoStart), state: t.autoStart))
        menu.addItem(NSMenuItem.separator())
        let legacy = NSMenuItem(title: "Fire Stick (legacy)", action: nil, keyEquivalent: "")
        let lsub = NSMenu()
        lsub.addItem(item("Sit With Dexter (Fire Stick)", #selector(sitWithDexter), "d"))
        lsub.addItem(item("🛑 Stop Sunshine", #selector(stopSunshine), "s"))
        lsub.addItem(item("Stop Mirrors", #selector(stopMirrors), "m"))
        legacy.submenu = lsub
        menu.addItem(legacy)
        menu.addItem(NSMenuItem.separator())
        if let available = AppUpdater.shared.availableRelease {
            let banner = item("Update Available (\(available.tagName))…", #selector(installAppUpdate))
            banner.toolTip = "Install DexCast \(available.tagName)"
            menu.addItem(banner)
        }
        let checkUpdates = item("Check for Updates…", #selector(checkForAppUpdates))
        checkUpdates.toolTip = "Check GitHub Releases for a newer version of DexCast"
        menu.addItem(checkUpdates)
        let update = item("Update Android device…", #selector(updateAndroidDevice))
        update.toolTip = "Install the matching DexCast version on a connected Android device"
        menu.addItem(update)
        menu.addItem(item("Open DexCast Dashboard", #selector(openDashboard), "o"))
        menu.addItem(item("Quit", #selector(quitApp), "q"))
    }

    // MARK: Q45 confidence summary (read-only: opening the menu never starts capture)

    private func updateStatusIcon() {
        let m = WebcamMixerController.shared
        let (symbol, text): (String, String) = m.privacyOn ? ("eye.slash.fill", "DexCast: Privacy on")
            : m.outputReady ? ("video.fill", "DexCast: camera live")
            : m.running ? ("video", "DexCast: mixer running, not sending fresh frames")
            : ("pawprint.fill", "DexCast")
        statusItem?.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: text)
        statusItem?.button?.toolTip = text
    }

    static func elapsed(since d: Date, now: Date = Date()) -> String {
        let s = max(0, Int(now.timeIntervalSince(d)))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }

    private func addMixerSection(_ menu: NSMenu) {
        let m = WebcamMixerController.shared
        let (symbol, color): (String, NSColor) = m.privacyOn ? ("eye.slash.fill", .systemRed)
            : m.outputReady ? ("video.fill", .systemGreen)
            : m.running ? ("exclamationmark.triangle.fill", .systemOrange) : ("stop.circle", .secondaryLabelColor)
        var line = m.running ? m.output : "Webcam mixer: off"
        if let since = m.liveSince, m.outputReady { line += " · live \(Self.elapsed(since: since))" }
        let head = NSMenuItem(title: line, action: nil, keyEquivalent: "")
        head.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [color]))
        head.attributedTitle = NSAttributedString(string: line, attributes: [.font: NSFont.menuFont(ofSize: 13), .foregroundColor: NSColor.labelColor])
        head.isEnabled = false
        menu.addItem(head)
        if !m.receiving.isEmpty, m.running {
            let r = NSMenuItem(title: "Call receives: " + m.receiving, action: nil, keyEquivalent: ""); r.isEnabled = false; menu.addItem(r)
        }
        let priv = item(m.privacyOn ? "Turn Privacy Off (show cameras)" : "Privacy: Hide All Cameras", #selector(togglePrivacy), state: m.privacyOn, enabled: m.running)
        priv.toolTip = m.running ? "The call sees a plain card. Mute the call app's microphone too." : "The mixer isn't running"
        menu.addItem(priv)
        menu.addItem(item("Open Webcam Mixer", #selector(openMixer)))
        if m.running, m.mode != "off" { menu.addItem(item("Stop Webcam Output", #selector(stopMixer))) }
        menu.addItem(NSMenuItem.separator())
    }

    @objc func togglePrivacy() {
        let m = WebcamMixerController.shared
        m.setPrivacy(!m.privacyOn) { ok in
            if !ok { NSSound.beep() }
        }
    }
    @objc func openMixer() { WebcamMixerController.shared.openWindow() }
    @objc func stopMixer() { WebcamMixerController.shared.stopAll() }

    @objc func checkForAppUpdates() { Task { @MainActor in AppUpdater.shared.checkForUpdates(interactive: true) } }
    @objc func installAppUpdate() { Task { @MainActor in AppUpdater.shared.promptAndInstall() } }
    @objc func updateAndroidDevice() { Task { @MainActor in AndroidUpdater.shared.start() } }
    @objc func toggleViewer() { TabletViewerController.shared.toggle() }
    @objc func setMirror() { TabletMirrorController.shared.setExtend(false) }
    @objc func setExtendMode() { TabletMirrorController.shared.setExtend(true) }
    @objc func chooseCastWindow() { CastableWindow.choose(using: TabletMirrorController.shared) }

    @objc func toggleRecording() { TabletMirrorController.shared.toggleRecording() }
    @objc func showRecordings() { TabletMirrorController.openRecordings() }
    @objc func askAccessibility() { TabletMirrorController.shared.requestAccessibility() }
    @objc func toggleLoginItem() { MenuBarPrefs.launchAtLogin.toggle() }
    @objc func toggleDockIcon() { MenuBarPrefs.showDockIcon.toggle(); MenuBarPrefs.applyDockIcon() }
    @objc func toggleAutoStart() { TabletMirrorController.shared.autoStart.toggle() }
    
    @objc func sitWithDexter() {
        AppState.shared.runAction("mac-fire")
    }
    
    @objc func stopSunshine() {
        AppState.shared.runAction("stop-sunshine")
    }
    
    @objc func stopMirrors() {
        AppState.shared.runAction("stop-mirrors")
    }
    
    @objc func toggleTabletMirror() {
        TabletMirrorController.shared.toggle()
    }
    
    @objc func openDashboard() {
        NSApp.activate(ignoringOtherApps: true)
        if let window = NSApp.windows.first(where: { $0.canBecomeMain }) ?? NSApp.windows.first {
            window.makeKeyAndOrderFront(nil)
        }
    }
    
    @objc func quitApp() {
        NSApp.terminate(nil)
    }
    
    private func setupGlobalHotkey() {
        var hotKeyRef: EventHotKeyRef?
        let gMyHotKeyID = EventHotKeyID(signature: 0x44584353, id: 1) // "DXCS" signature in hex
        
        var eventType = EventTypeSpec()
        eventType.eventClass = OSType(kEventClassKeyboard)
        eventType.eventKind = UInt32(kEventHotKeyPressed)
        
        let handler: EventHandlerUPP = { (nextHandler, theEvent, userData) -> OSStatus in
            DispatchQueue.main.async {
                // Primary flow: the global hotkey now starts/stops casting to the tablet.
                TabletMirrorController.shared.toggle()
            }
            return CallNextEventHandler(nextHandler, theEvent)
        }
        
        InstallEventHandler(GetApplicationEventTarget(), handler, 1, &eventType, nil, nil)
        
        // cmdKey = 0x0100, optionKey = 0x0800
        let modifiers = 0x0100 | 0x0800
        RegisterEventHotKey(2, UInt32(modifiers), gMyHotKeyID, GetApplicationEventTarget(), 0, &hotKeyRef)
    }
}


/// v5 menu bar mode settings.
enum MenuBarPrefs {
    /// SMAppService.mainApp registers DexCast.app itself as a login item (macOS 13+).
    /// The user may have to approve it in System Settings → General → Login Items.
    static var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                NSLog("DexCast: login item change failed: \(error.localizedDescription)")
                if SMAppService.mainApp.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
            }
        }
    }

    static var showDockIcon: Bool {
        get { UserDefaults.standard.object(forKey: "showDockIcon") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "showDockIcon") }
    }

    static func applyDockIcon() {
        NSApp.setActivationPolicy(showDockIcon ? .regular : .accessory)
        if !showDockIcon { NSApp.activate(ignoringOtherApps: true) }
    }
}
