// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "DexCastTablet",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "DexMirrorProtocol", targets: ["DexMirrorProtocol"]),
        .executable(name: "dexcast-tablet-host", targets: ["dexcast-tablet-host"]),
    ],
    targets: [
        // Pure Foundation code: packet header, fragmentation, FEC, reassembly,
        // control messages, Annex B conversion, pairing and LAN checks.
        // Builds and tests on Linux as well as macOS.
        .target(name: "DexMirrorProtocol"),
        // The macOS host: ScreenCaptureKit + VideoToolbox + Network.framework.
        // On non-Apple platforms it compiles to a stub that exits with an error.
        .executableTarget(name: "dexcast-tablet-host", dependencies: ["DexMirrorProtocol"]),
        .testTarget(name: "DexMirrorProtocolTests", dependencies: ["DexMirrorProtocol"]),
    ]
)
