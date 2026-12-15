import AppKit
import CryptoKit
import UniformTypeIdentifiers

@MainActor
final class AndroidUpdater {
    static let shared = AndroidUpdater()
    private var running = false
    private nonisolated static let package = "com.westkitty.dexcast.tablet"
    private nonisolated static let apkName = "DexCast-Android.apk"

    func start() {
        guard !running else { return }
        running = true
        Task {
            defer { running = false }
            do { try await update() }
            catch { show("Couldn't update DexCast", error.localizedDescription) }
        }
    }

    private func update() async throws {
        guard let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              version.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil else {
            throw Failure("This Mac app does not have a valid release version.")
        }
        guard let adb = Self.adb() else {
            throw Failure("ADB was not found. Use the Android SDK's platform-tools or add adb to your PATH.")
        }
        let list = try await Self.run(adb, ["devices", "-l"])
        guard list.success else { throw Failure("ADB couldn't list devices. \(list.summary)") }
        let devices = Self.connectedDevices(list.text)
        guard !devices.isEmpty else {
            show("No Android device is ready", "Turn on Wireless debugging on the phone or tablet and connect it with ADB. If Android asks to allow debugging, tap Allow.")
            return
        }
        guard let device = choose(devices) else { return }
        let probe = try await Self.run(adb, ["-s", device.serial, "shell", "dumpsys", "package", Self.package])
        guard probe.success else { throw Failure("Couldn't read the version on \(device.label). Check the ADB connection and try again.") }
        let installed = Self.version(in: probe.text)
        if installed == version {
            show("DexCast is up to date", "\(device.label) already has version \(version).")
            return
        }
        let current = installed ?? "DexCast is not installed"
        // C18: never update in the middle of a session without a deliberate yes.
        let live = WebcamMixerController.shared.outputState == OutputState.sendingFresh.rawValue || TabletMirrorController.shared.running
            || TabletViewers.shared.keys.contains { TabletViewers.shared.controller($0).running }
        let warning = live ? "\n\nDexCast is live right now (webcam, casting or viewing). Updating restarts the Android app and interrupts it." : ""
        let alert = dialog("Update \(device.label)?", "Current version: \(current)\nNew version: \(version)\nApp data stays on the device." + warning)
        alert.addButton(withTitle: "Update")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let progress = progressWindow(for: device.label)
        progress.makeKeyAndOrderFront(nil)
        defer { progress.orderOut(nil) }

        let apk: URL
        let downloaded: Bool
        do {
            apk = try await Self.fetchRelease(version: version)
            downloaded = true
        } catch {
            progress.orderOut(nil)
            guard let selected = pickAPK(version: version, detail: error.localizedDescription) else { return }
            try await Self.verifyLocalAPK(selected, version: version)
            apk = selected
            downloaded = false
            progress.makeKeyAndOrderFront(nil)
        }
        defer { if downloaded { try? FileManager.default.removeItem(at: apk) } }
        let result = try await Self.run(adb, ["-s", device.serial, "install", "-r", apk.path], timeout: 120)
        guard result.success else {
            if result.text.contains("INSTALL_FAILED_UPDATE_INCOMPATIBLE") {
                throw Failure("This APK was signed with a different key. Choose an APK signed with the key used by the installed version. The existing app and data were kept.")
            }
            throw Failure("Android didn't install the update. \(result.summary)")
        }
        let readback = try await Self.run(adb, ["-s", device.serial, "shell", "dumpsys", "package", Self.package])
        guard readback.success, Self.version(in: readback.text) == version else {
            throw Failure("ADB finished the install, but DexCast couldn't confirm the new version. Check the device's app info.")
        }
        progress.orderOut(nil)
        show("DexCast updated", "\(device.label) has version \(version).")
    }

    private struct Device {
        var serial: String
        var model: String
        var label: String { model.isEmpty ? serial : model }
    }

    private nonisolated static func connectedDevices(_ raw: String) -> [Device] {
        raw.split(whereSeparator: \.isNewline).compactMap { line in
            let parts = line.split(whereSeparator: \.isWhitespace)
            guard parts.count >= 2, parts[1] == "device" else { return nil }
            let model = parts.first(where: { $0.hasPrefix("model:") }).map { String($0.dropFirst(6)) } ?? ""
            return Device(serial: String(parts[0]), model: model.replacingOccurrences(of: "_", with: " "))
        }
    }

    private nonisolated static func version(in output: String) -> String? {
        let line = output.split(whereSeparator: \.isNewline).map {
            $0.trimmingCharacters(in: .whitespaces)
        }.first { $0.hasPrefix("versionName=") }
        return line.map { String($0.dropFirst("versionName=".count)) }
    }

    private func choose(_ devices: [Device]) -> Device? {
        if devices.count == 1 { return devices[0] }
        let choices = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 320, height: 26))
        choices.setAccessibilityLabel("Android device")
        choices.toolTip = "Pick the device to update"
        choices.addItems(withTitles: devices.map { "\($0.label) (\($0.serial))" })
        let alert = dialog("Choose an Android device", "More than one device is connected to ADB.")
        alert.accessoryView = choices
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn, devices.indices.contains(choices.indexOfSelectedItem) else { return nil }
        return devices[choices.indexOfSelectedItem]
    }

    private func progressWindow(for device: String) -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 88),
                            styleMask: [.titled], backing: .buffered, defer: false)
        panel.title = "Updating \(device)…"
        let message = NSTextField(labelWithString: "Keep the device connected to ADB.")
        message.font = .systemFont(ofSize: 13)
        message.frame = NSRect(x: 22, y: 46, width: 316, height: 20)
        let bar = NSProgressIndicator(frame: NSRect(x: 22, y: 20, width: 316, height: 16))
        bar.style = .bar
        bar.isIndeterminate = true
        bar.setAccessibilityLabel("Update in progress")
        panel.contentView?.addSubview(message)
        panel.contentView?.addSubview(bar)
        bar.startAnimation(nil)
        panel.center()
        return panel
    }

    private func dialog(_ title: String, _ detail: String) -> NSAlert {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        return alert
    }

    private func show(_ title: String, _ detail: String) {
        let alert = dialog(title, detail)
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private func pickAPK(version: String, detail: String) -> URL? {
        let alert = dialog("Release APK unavailable", detail)
        alert.addButton(withTitle: "Choose APK…")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let panel = NSOpenPanel()
        panel.message = "Choose a DexCast \(version) APK."
        panel.allowedContentTypes = [UTType(filenameExtension: "apk") ?? .data]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        return panel.runModal() == .OK ? panel.url : nil
    }

    private nonisolated static func adb() -> URL? {
        let env = ProcessInfo.processInfo.environment
        let paths = sdkRoots().map { "\($0)/platform-tools/adb" } +
            (env["PATH"] ?? "").split(separator: ":").map { "\($0)/adb" } +
            ["/opt/homebrew/bin/adb", "/usr/local/bin/adb"]
        return paths.first(where: FileManager.default.isExecutableFile).map { URL(fileURLWithPath: $0) }
    }

    private nonisolated static func sdkRoots() -> [String] {
        let environment = ProcessInfo.processInfo.environment
        return [environment["ANDROID_HOME"], environment["ANDROID_SDK_ROOT"]].compactMap { $0 } +
            [FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Android/sdk").path]
    }

    private nonisolated static func verifyLocalAPK(_ apk: URL, version: String) async throws {
        let executables = sdkRoots().flatMap { root -> [URL] in
            let buildTools = URL(fileURLWithPath: root).appendingPathComponent("build-tools")
            let versions = (try? FileManager.default.contentsOfDirectory(at: buildTools, includingPropertiesForKeys: nil)) ?? []
            return versions.sorted { $0.lastPathComponent.compare($1.lastPathComponent, options: .numeric) == .orderedDescending }
                .map { $0.appendingPathComponent("aapt") }
        }
        guard let tool = executables.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            throw Failure("Couldn't verify the APK. Android SDK Build Tools (aapt) were not found.")
        }
        let info = try await run(tool, ["dump", "badging", apk.path])
        let first = info.text.split(whereSeparator: \.isNewline).first ?? ""
        guard info.success, first.hasPrefix("package: name='\(package)' "),
              first.contains("versionName='\(version)'") else {
            throw Failure("Choose an APK for DexCast \(version).")
        }
    }

    private nonisolated static func fetchRelease(version: String) async throws -> URL {
        let base = URL(string: "https://github.com/westkitty/DexCast/releases/download/v\(version)/")!
        let (sums, headers) = try await URLSession.shared.data(from: base.appendingPathComponent("SHA256SUMS.txt"))
        guard (headers as? HTTPURLResponse)?.statusCode == 200, sums.count < 65_536,
              let contents = String(data: sums, encoding: .utf8),
              let expected = contents.split(whereSeparator: \.isNewline).compactMap({ line -> String? in
                  let parts = line.split(whereSeparator: \.isWhitespace)
                  guard parts.count == 2, parts[1] == apkName,
                        parts[0].range(of: #"^[a-fA-F0-9]{64}$"#, options: .regularExpression) != nil else { return nil }
                  return parts[0].lowercased()
              }).first else {
            throw Failure("There is no verified release APK for \(version).")
        }
        let (temp, response) = try await URLSession.shared.download(from: base.appendingPathComponent(apkName))
        defer { try? FileManager.default.removeItem(at: temp) }
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let count = try temp.resourceValues(forKeys: [.fileSizeKey]).fileSize, (1...134_217_728).contains(count) else {
            throw Failure("GitHub didn't return the expected Android APK.")
        }
        let file = try FileHandle(forReadingFrom: temp)
        defer { try? file.close() }
        var digest = SHA256()
        while let chunk = try file.read(upToCount: 64 * 1024), !chunk.isEmpty { digest.update(data: chunk) }
        guard digest.finalize().map({ String(format: "%02x", $0) }).joined() == expected else {
            throw Failure("The APK checksum doesn't match the release.")
        }
        let target = FileManager.default.temporaryDirectory
            .appendingPathComponent("DexCast-update-\(version)-\(ProcessInfo.processInfo.processIdentifier).apk")
        try FileManager.default.moveItem(at: temp, to: target)
        return target
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private struct CommandResult {
        let status: Int32
        let text: String
        var success: Bool { status == 0 }
        var summary: String { String(text.trimmingCharacters(in: .whitespacesAndNewlines).suffix(350)) }
    }

    private nonisolated static func run(_ executable: URL, _ arguments: [String], timeout: TimeInterval = 15) async throws -> CommandResult {
        try await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = executable
            process.arguments = arguments
            let output = Pipe()
            process.standardOutput = output
            process.standardError = output
            try process.run()
            let stop = DispatchWorkItem { if process.isRunning { process.terminate() } }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: stop)
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            stop.cancel()
            return CommandResult(status: process.terminationStatus, text: String(decoding: data, as: UTF8.self))
        }.value
    }
}
