#if os(macOS)
import Foundation
if CommandLine.arguments.dropFirst().first == "view" {
    ViewerMain.run(Array(CommandLine.arguments.dropFirst(2)))
} else if CommandLine.arguments.dropFirst().first == "devices" {
    DevicesMain.run(Array(CommandLine.arguments.dropFirst(2)))
} else if CommandLine.arguments.dropFirst().first == "webcam" {
    WebcamMain.run(Array(CommandLine.arguments.dropFirst(2)))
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
