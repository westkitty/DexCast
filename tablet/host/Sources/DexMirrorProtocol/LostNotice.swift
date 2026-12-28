/// What a View window says when a picture that was showing ends.
public struct LostNotice: Equatable {
    public static let title = "Connection lost"
    public let detail: String

    /// `closedByDevice`: the device ended the connection itself, rather than going quiet.
    public init(device: String, closedByDevice: Bool) {
        detail = closedByDevice
            ? "\(device) stopped sharing. Share again on it and the picture comes back here."
            : "Can't reach \(device). Trying to reconnect…"
    }
}
