import SwiftUI

@main
struct DexCastApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    
    @AppStorage("operatorAppearance") private var appearance = DexCastAppearance.system

    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(appearance.scheme)
                .tint(appearance.accent)
        }
        .windowStyle(.hiddenTitleBar)
        // dexcast:// links go to AppDelegate.application(_:open:) and run a routine; they never open another window.
        .handlesExternalEvents(matching: [])
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { AppUpdater.shared.checkForUpdates(interactive: true) }
                    .help("Check GitHub Releases for a newer version of DexCast")
                Button("Update Android device…") { AndroidUpdater.shared.start() }
                    .help("Install the matching DexCast version on a connected Android device")
            }
        }
    }
}
