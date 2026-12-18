import AppKit
import CryptoKit
import Foundation

/// Lightweight macOS GitHub Releases update checker & one-click updater.
/// Checks on launch (throttled) and on demand via "Check for Updates…".
/// If `dexcast-update` is installed locally, runs it to update Mac + Android together;
/// otherwise downloads, verifies SHA-256, extracts, and reveals the new release cleanly.
@MainActor
final class AppUpdater: ObservableObject {
    static let shared = AppUpdater()

    @Published private(set) var availableRelease: GitHubRelease?
    @Published private(set) var checking = false
    @Published private(set) var updating = false
    @Published private(set) var statusMessage: String?

    private static let lastCheckKey = "dexcast.lastUpdateCheckEpoch"
    private static let checkIntervalSeconds: TimeInterval = 6 * 60 * 60 // 6 hours

    var currentVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.0.0"
    }

    func checkForUpdates(interactive: Bool) {
        guard !checking else { return }
        if !interactive {
            let last = UserDefaults.standard.double(forKey: Self.lastCheckKey)
            if last > 0, Date().timeIntervalSince1970 - last < Self.checkIntervalSeconds {
                return
            }
        }
        checking = true
        let current = currentVersion
        Task {
            defer { checking = false }
            do {
                var request = URLRequest(url: ReleaseUpdate.latestReleaseAPI)
                request.timeoutInterval = 10
                request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
                request.setValue("DexCast-macOS/\(current)", forHTTPHeaderField: "User-Agent")
                let (data, response) = try await URLSession.shared.data(for: request)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                    if interactive {
                        showAlert("Couldn't check for updates", "GitHub returned an unexpected response. Try again later.")
                    }
                    return
                }
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastCheckKey)
                guard let release = ReleaseUpdate.parseLatestRelease(data: data) else {
                    if interactive {
                        showAlert("Couldn't check for updates", "No published release was found.")
                    }
                    return
                }
                if ReleaseUpdate.isNewer(release.version, than: current) {
                    availableRelease = release
                    if interactive {
                        promptAndInstall(release)
                    }
                } else {
                    availableRelease = nil
                    if interactive {
                        showAlert("DexCast is up to date", "You are running DexCast \(current), which is the latest version.")
                    }
                }
            } catch {
                if interactive {
                    showAlert("Couldn't check for updates", error.localizedDescription)
                }
            }
        }
    }

    func promptAndInstall(_ release: GitHubRelease? = nil) {
        guard let target = release ?? availableRelease, !updating else { return }
        let live = WebcamMixerController.shared.outputState == OutputState.sendingFresh.rawValue
            || TabletMirrorController.shared.running
            || TabletViewers.shared.keys.contains { TabletViewers.shared.controller($0).running }
        let cli = Self.findUpdaterCLI()
        let detailBase = cli != nil
            ? "DexCast \(target.tagName) is available (you have \(currentVersion)).\n\nDexCast will run dexcast-update to update this Mac and any connected Android devices."
            : "DexCast \(target.tagName) is available (you have \(currentVersion)).\n\nDexCast will download and verify the signed macOS release for you."
        let warning = live ? "\n\nDexCast is live right now (webcam, casting or viewing). Updating will restart the app." : ""

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Update to DexCast \(target.tagName)?"
        alert.informativeText = detailBase + warning
        alert.addButton(withTitle: cli != nil ? "Update Now" : "Download Update")
        if target.htmlURL != nil {
            alert.addButton(withTitle: "Open Release Page")
        }
        alert.addButton(withTitle: "Later")

        let choice = alert.runModal()
        if choice == .alertFirstButtonReturn {
            if let cli {
                runUpdaterCLI(cli)
            } else {
                downloadAndReveal(target)
            }
        } else if choice == .alertSecondButtonReturn, let url = target.htmlURL {
            NSWorkspace.shared.open(url)
        }
    }

    private func runUpdaterCLI(_ cli: URL) {
        updating = true
        statusMessage = "Running dexcast-update…"
        let logURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/dexcast-update.log")
        try? FileManager.default.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/nohup")
        process.arguments = [cli.path]
        if let handle = Self.openLogFile(at: logURL) {
            process.standardOutput = handle
            process.standardError = handle
        }
        do {
            try process.run()
            statusMessage = "Updating in background (log: ~/Library/Logs/dexcast-update.log)"
        } catch {
            updating = false
            statusMessage = nil
            showAlert("Couldn't start dexcast-update", error.localizedDescription)
        }
    }

    private func downloadAndReveal(_ release: GitHubRelease) {
        guard let zipURL = release.macAssetURL, let zipName = release.macAssetName else {
            if let html = release.htmlURL { NSWorkspace.shared.open(html) }
            return
        }
        updating = true
        statusMessage = "Downloading \(release.tagName)…"
        Task {
            defer { updating = false }
            do {
                let (tempZip, response) = try await URLSession.shared.download(from: zipURL)
                defer { try? FileManager.default.removeItem(at: tempZip) }
                guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                    throw UpdateError("GitHub didn't return the macOS update archive.")
                }

                if let sumsURL = release.checksumsURL {
                    statusMessage = "Verifying \(release.tagName)…"
                    let (sumsData, sumsResp) = try await URLSession.shared.data(from: sumsURL)
                    guard (sumsResp as? HTTPURLResponse)?.statusCode == 200,
                          let sumsText = String(data: sumsData, encoding: .utf8),
                          let expected = ReleaseUpdate.parseSHA256Sums(sumsText, for: zipName) else {
                        throw UpdateError("Couldn't verify release checksum for \(zipName).")
                    }
                    let actual = try Self.sha256Hex(of: tempZip)
                    guard actual == expected else {
                        throw UpdateError("Downloaded archive checksum didn't match the release.")
                    }
                }

                let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
                    ?? FileManager.default.temporaryDirectory
                let destDir = downloads.appendingPathComponent("DexCast-\(release.tagName)", isDirectory: true)
                try? FileManager.default.removeItem(at: destDir)
                try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)

                let ditto = Process()
                ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                ditto.arguments = ["-x", "-k", tempZip.path, destDir.path]
                try ditto.run()
                ditto.waitUntilExit()
                guard ditto.terminationStatus == 0 else {
                    throw UpdateError("Couldn't unpack the downloaded archive.")
                }

                let appURL = destDir.appendingPathComponent("DexCast.app")
                guard FileManager.default.fileExists(atPath: appURL.path) else {
                    throw UpdateError("Extracted archive did not contain DexCast.app.")
                }

                statusMessage = nil
                NSWorkspace.shared.activateFileViewerSelecting([appURL])
                showAlert(
                    "DexCast \(release.tagName) downloaded",
                    "The verified DexCast.app is selected in Finder. Drag it to Applications to finish updating (or install dexcast-update for one-click updates)."
                )
            } catch {
                statusMessage = nil
                showAlert("Update download failed", error.localizedDescription)
            }
        }
    }

    private nonisolated static func findUpdaterCLI() -> URL? {
        let env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [
            "/usr/local/bin/dexcast-update",
            "/opt/homebrew/bin/dexcast-update",
            "\(home)/.local/bin/dexcast-update",
        ] + (env["PATH"] ?? "").split(separator: ":").map { "\($0)/dexcast-update" }
        return candidates.first(where: FileManager.default.isExecutableFile).map { URL(fileURLWithPath: $0) }
    }

    private nonisolated static func sha256Hex(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private nonisolated static func openLogFile(at url: URL) -> FileHandle? {
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        let handle = try? FileHandle(forWritingTo: url)
        handle?.seekToEndOfFile()
        return handle
    }

    private func showAlert(_ title: String, _ detail: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private struct UpdateError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
}
