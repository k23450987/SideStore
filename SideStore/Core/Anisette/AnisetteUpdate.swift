import Foundation

/// Only these values can be changed by a fetch. Keep the original representation
/// of identifiers from older backups, including base64-encoded UUIDs.
struct AnisetteState: Sendable, Equatable {
    var identifier: String?
    var provisioning: String?
    var server: String
    var acceptedLegacyServer: String?
    let onDevice: Bool
    let rotationDisabled: Bool
    let serverList: String

    var deviceID: UUID? {
        guard let identifier else { return nil }
        if let id = UUID(uuidString: identifier) { return id }
        guard let data = Data(base64Encoded: identifier), data.count == 16 else { return nil }
        return data.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }
}

/// SideSign reports the selected server via synchronous @Sendable callbacks.
/// Record those changes in memory until the caller accepts the whole attempt.
final class AnisetteUpdate: @unchecked Sendable {
    let original: AnisetteState
    let deviceID: UUID
    private let lock = NSLock()
    private var proposed: AnisetteState

    init(_ original: AnisetteState) {
        self.original = original
        proposed = original
        if let existing = original.deviceID {
            deviceID = existing
        } else {
            deviceID = UUID()
            proposed.identifier = deviceID.uuidString
        }
    }

    var state: AnisetteState { lock.withLock { proposed } }

    func select(_ server: URL) {
        lock.withLock { proposed.server = server.absoluteString }
    }

    func acceptLegacyServer(_ server: URL) {
        lock.withLock { proposed.acceptedLegacyServer = server.absoluteString }
    }

    func provision(_ data: Data?) {
        guard let data else { return }
        lock.withLock { proposed.provisioning = data.base64EncodedString() }
    }

    /// A newer refresh, settings edit or import wins over a slow login.
    func changes(ifCurrent current: AnisetteState) -> AnisetteState? {
        guard original == current else { return nil }
        let candidate = state
        return candidate == original ? nil : candidate
    }
}
