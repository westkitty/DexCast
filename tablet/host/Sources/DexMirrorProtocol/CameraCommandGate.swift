import Foundation

/// Command admission is separate from device transport and local operator confirmation.
/// Bind Grant to the identity returned by a private, authenticated host adapter, never to request JSON.
public enum CameraCommandGate {
    public enum Action: String, CaseIterable, Codable { case status, start, switchLens, stop }
    public enum Lens: String, Codable { case front, rear }

    public struct Grant {
        public let allowedDevices: Set<String>
        public let allowedActions: Set<Action>
        public init(allowedDevices: Set<String>, allowedActions: Set<Action>) {
            self.allowedDevices = allowedDevices; self.allowedActions = allowedActions
        }
    }

    public struct Request: Codable {
        public let id: UUID
        public let action: Action
        public let device: String
        public let draftScene: String?
        public let lens: Lens?
        public let issuedAt: Double
        public init(id: UUID, action: Action, device: String, draftScene: String?, lens: Lens?, issuedAt: Double) {
            self.id = id; self.action = action; self.device = device; self.draftScene = draftScene
            self.lens = lens; self.issuedAt = issuedAt
        }
    }

    public struct Device {
        public let paired: Bool
        public let available: Bool
        public let connected: Bool
        public let explicitRemoteCaptureAllowed: Bool
        public let isUsedByProgram: Bool
        public let draftScenes: Set<String>
        public init(paired: Bool, available: Bool, connected: Bool, explicitRemoteCaptureAllowed: Bool,
                    isUsedByProgram: Bool, draftScenes: Set<String>) {
            self.paired = paired; self.available = available; self.connected = connected
            self.explicitRemoteCaptureAllowed = explicitRemoteCaptureAllowed
            self.isUsedByProgram = isUsedByProgram; self.draftScenes = draftScenes
        }
    }

    public enum Decision: Equatable {
        case readStatus
        case requestStop
        case requestDraftChange
        case block(String)
    }

    /// Timestamp is assigned in the current host clock by the authenticated broker.
    public static func evaluate(_ request: Request, grant: Grant, device: Device, now: Double,
                                previousRequests: Set<UUID>) -> Decision {
        guard request.issuedAt.isFinite, now.isFinite,
              (0...5).contains(now - request.issuedAt), !previousRequests.contains(request.id) else {
            return .block("Request expired or was already handled")
        }
        guard grant.allowedDevices.contains(request.device), grant.allowedActions.contains(request.action), device.paired else {
            return .block("Not authorized for this paired device and action")
        }
        switch request.action {
        case .status:
            guard request.lens == nil, request.draftScene == nil else { return .block("Status does not modify capture") }
            return .readStatus
        case .stop:
            guard request.lens == nil, request.draftScene == nil else { return .block("Stop does not select a lens or scene") }
            return device.connected ? .requestStop : .block("Device is offline; stop locally on the device")
        case .start, .switchLens:
            guard let draft = request.draftScene, device.draftScenes.contains(draft), request.lens != nil else {
                return .block("Choose an existing draft scene and named lens")
            }
            guard device.available, device.connected, device.explicitRemoteCaptureAllowed else {
                return .block("Open DexCast on the paired device and allow this action there")
            }
            guard !device.isUsedByProgram else { return .block("That hardware is currently on air") }
            return .requestDraftChange
        }
    }
}
