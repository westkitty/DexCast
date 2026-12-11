import AppKit
import Carbon
import ServiceManagement

class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var statusItem: NSStatusItem?
    
    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem?.button {
            button.image = NSImage(systemSymbolName: "pawprint.fill", accessibilityDescription: "DexCast")
        }
        setupMenu()
        setupGlobalHotkey()
        // v5 menu bar mode: optionally no Dock icon, and Cast to Tablet ready at launch so the
        // tablet can wake-and-connect without anyone touching the Mac.
        MenuBarPrefs.applyDockIcon()
        // v8.5: the Webcam Mixer keeps "OBS Virtual Camera" fed (headless) with the user's mix or preset.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { _ = WebcamMixerController.shared }
        if TabletMirrorController.shared.autoStart {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { TabletMirrorController.shared.start() }
        }
    }

    /// With no Dock icon, closing the last window must not quit: the menu bar item stays.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func setupMenu() {
        let menu = NSMenu()
        menu.delegate = self
        statusItem?.menu = menu
        rebuildMenu(menu)
    }

    func menuNeedsUpdate(_ menu: NSMenu) { rebuildMenu(menu) }

    private func item(_ title: String, _ action: Selector, _ key: String = "", state: Bool? = nil, enabled: Bool = true) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.target = self
        if let s = state { i.state = s ? .on : .off }
        i.isEnabled = enabled
        return i
    }

    private func rebuildMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.autoenablesItems = false
        let t = TabletMirrorController.shared
        let v = TabletViewerController.shared
        let header = NSMenuItem(title: t.running ? (t.clientName.isEmpty ? "Cast to Tablet: waiting for the tablet" : "Casting to \(t.clientName)") : "Cast to Tablet: off", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(item(t.running ? "Stop Cast to Tablet" : "🐾 Cast to Tablet", #selector(toggleTabletMirror), "t"))
        menu.addItem(item(v.running ? "Stop Viewing Tablet" : "View Tablet on Mac", #selector(toggleViewer), "v"))
        menu.addItem(item("Mirror", #selector(setMirror), state: !t.extend, enabled: t.castWindowID == nil))
        menu.addItem(item("Extend (tablet as second display)", #selector(setExtendMode), state: t.extend, enabled: t.castWindowID == nil))
        let castItem = NSMenuItem(title: t.castWindowID == nil ? "Cast Window" : "Cast Window: \(t.castWindowName)", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        let whole = item("Whole screen", #selector(castWhole), state: t.castWindowID == nil)
        sub.addItem(whole)
        sub.addItem(.separator())
        for w in CastableWindow.list() {
            let i = item(w.title, #selector(castWindowItem(_:)), state: t.castWindowID == Int(w.id))
            i.tag = Int(w.id)
            i.representedObject = w.title
            sub.addItem(i)
        }
        castItem.submenu = sub
        menu.addItem(castItem)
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
        let update = item("Update Android device…", #selector(updateAndroidDevice))
        update.toolTip = "Install the matching DexCast version on a connected Android device"
        menu.addItem(update)
        menu.addItem(item("Open DexCast Dashboard", #selector(openDashboard), "o"))
        menu.addItem(item("Quit", #selector(quitApp), "q"))
    }

    @objc func updateAndroidDevice() { Task { @MainActor in AndroidUpdater.shared.start() } }
    @objc func toggleViewer() { TabletViewerController.shared.toggle() }
    @objc func setMirror() { TabletMirrorController.shared.setExtend(false) }
    @objc func setExtendMode() { TabletMirrorController.shared.setExtend(true) }
    @objc func castWhole() { TabletMirrorController.shared.castWindow(nil) }
    @objc func castWindowItem(_ sender: NSMenuItem) {
        TabletMirrorController.shared.castWindow(CastableWindow(id: UInt32(sender.tag), title: sender.representedObject as? String ?? "Window"))
    }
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
