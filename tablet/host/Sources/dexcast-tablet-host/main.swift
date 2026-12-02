#if os(macOS)
import Foundation
HostMain.run()
#else
import Foundation
FileHandle.standardError.write("dexcast-tablet-host only runs on macOS (it needs ScreenCaptureKit and VideoToolbox).\n".data(using: .utf8)!)
exit(2)
#endif
