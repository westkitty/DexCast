import SwiftUI

@main
struct DexCastApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    
    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(.dark)
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Update Android device…") { AndroidUpdater.shared.start() }
                    .help("Install the matching DexCast version on a connected Android device")
            }
        }
    }
}
