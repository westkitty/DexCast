#if os(macOS)
import Foundation
if CommandLine.arguments.dropFirst().first == "view" {
    ViewerMain.run(Array(CommandLine.arguments.dropFirst(2)))
} else if CommandLine.arguments.dropFirst().first == "devices" {
    DevicesMain.run(Array(CommandLine.arguments.dropFirst(2)))
} else if CommandLine.arguments.dropFirst().first == "webcam" {
    // v8.5: the old background "Zoom camera" feeder is now the mixer running headless with one camera
    // (WebcamMain/WebcamOut are no longer reachable: the mixer is the only virtual-camera writer).
    let a = Array(CommandLine.arguments.dropFirst(2))
    let name = a.firstIndex(of: "--bonjour").flatMap { a.indices.contains($0 + 1) ? a[$0 + 1] : nil }
    MixerMain.run(["--headless"] + (name.map { ["--preset", "single:" + $0] } ?? []))
} else if CommandLine.arguments.dropFirst().first == "mixer" {
    MixerMain.run(Array(CommandLine.arguments.dropFirst(2)))
} else {
    HostMain.run()
}
#else
import Foundation
FileHandle.standardError.write("dexcast-tablet-host only runs on macOS (it needs ScreenCaptureKit and VideoToolbox).\n".data(using: .utf8)!)
exit(2)
#endif
