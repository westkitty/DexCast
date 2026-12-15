import Foundation

/// Q17: what an Android device reports about itself. Every field is optional: nil means the device didn't or
/// couldn't say, and the Mac shows "unknown", never a guess.
public struct DeviceHealth: Codable, Equatable {
    public static let feature = "device-health"
    public var battery: Int?          // percent
    public var charging: Bool?
    public var temperatureC: Double?  // battery temperature
    public var thermal: String?       // none, light, moderate, severe, critical, emergency, shutdown
    public var wifiRssi: Int?         // dBm
    public var linkMbps: Int?
    public init(battery: Int? = nil, charging: Bool? = nil, temperatureC: Double? = nil, thermal: String? = nil,
                wifiRssi: Int? = nil, linkMbps: Int? = nil) {
        self.battery = battery; self.charging = charging; self.temperatureC = temperatureC; self.thermal = thermal
        self.wifiRssi = wifiRssi; self.linkMbps = linkMbps
    }

    /// Values outside physical ranges are dropped rather than shown.
    public var sanitized: DeviceHealth {
        var h = self
        if let b = h.battery, !(0...100).contains(b) { h.battery = nil }
        if let t = h.temperatureC, !(-40...120).contains(t) { h.temperatureC = nil }
        if let r = h.wifiRssi, !(-127...0).contains(r) { h.wifiRssi = nil }
        if let l = h.linkMbps, !(1...10_000).contains(l) { h.linkMbps = nil }
        if let th = h.thermal, !["none", "light", "moderate", "severe", "critical", "emergency", "shutdown"].contains(th) { h.thermal = nil }
        return h
    }

    /// Worth telling the operator about before it becomes a problem.
    public var warning: String? {
        if let th = thermal, ["severe", "critical", "emergency", "shutdown"].contains(th) { return "Device is very hot (\(th)): it may slow down or stop the camera" }
        if let b = battery, b <= 15, charging != true { return "Battery \(b)% and not charging" }
        if let r = wifiRssi, r <= -75 { return "Weak Wi-Fi (\(r) dBm)" }
        return nil
    }

    /// One line for a status area. `age` is seconds since the report arrived; old reports say so.
    public func line(age: Double) -> String {
        if age > 30 { return "Device health: no report for \(Int(age)) s (stale)" }
        let bat = battery.map { "\($0)%" + (charging == true ? " charging" : charging == false ? "" : " (charging unknown)") } ?? "battery unknown"
        let temp = temperatureC.map { String(format: "%.0f °C", $0) } ?? "temperature unknown"
        let th = thermal.map { $0 == "none" ? "normal" : $0 } ?? "thermal unknown"
        let net = wifiRssi.map { "Wi-Fi \($0) dBm" + (linkMbps.map { " · \($0) Mbps" } ?? "") } ?? "Wi-Fi unknown"
        return "Battery \(bat) · \(temp) (\(th)) · \(net)"
    }
}
