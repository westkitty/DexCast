#if os(macOS)
import Foundation
import DexMirrorProtocol

/// v8.3: `DexCastViewer devices` — the DexCast app's view of the per-device pairings (no tokens printed).
///   devices            migrate old files once, then print [{"bonjour","name","host"}] as JSON
///   devices --forget N forget one device's pairing (the others are untouched)
enum DevicesMain {
    static func run(_ args: [String]) -> Never {
        let store = DeviceTrustStore()
        if args.first == "--forget", args.count >= 2 {
            store.forget(args[1])
            print("{\"forgot\":\(String(reflecting: args[1]))}")
            exit(0)
        }
        let migrated = store.migrate()
        let list: [[String: String]] = store.all().map { t in
            var d = ["bonjour": t.bonjour ?? ""]
            if let n = t.name { d["name"] = n }
            if let h = t.host { d["host"] = h }
            return d
        }
        let out: [String: Any] = ["devices": list, "migrated": migrated]
        let data = (try? JSONSerialization.data(withJSONObject: out, options: [.sortedKeys])) ?? Data("{}".utf8)
        print(String(decoding: data, as: UTF8.self))
        exit(0)
    }
}
#endif
