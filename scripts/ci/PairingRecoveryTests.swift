import Foundation
import MinimuxerCommon

@main
struct PairingRecoveryTests {
    static func main() throws {
        // Synthetic plist fields exercise the actual parser. No device or saved pairing is used.
        let bytes = Data(repeating: 1, count: 32)
        let rp: [String: Any] = ["identifier": "test", "private_key": bytes, "public_key": bytes]
        let ld: [String: Any] = [
            "WiFiMACAddress": "test", "SystemBUID": "test", "HostID": "test", "UDID": "test",
            "HostCertificate": bytes, "RootCertificate": bytes, "DeviceCertificate": bytes,
            "HostPrivateKey": bytes, "RootPrivateKey": bytes, "EscrowBag": bytes
        ]
        func xml(_ fields: [String: Any]) throws -> String {
            let data = try PropertyListSerialization.data(fromPropertyList: fields, format: .xml, options: 0)
            return String(decoding: data, as: UTF8.self)
        }
        let remote = try xml(rp)
        let lockdown = try xml(ld)
        let both: [PairingProtocol: String] = [.rppairing: remote, .lockdown: lockdown]
        func selection(_ files: [PairingProtocol: String], preferred: PairingProtocol? = nil,
                       recorded: PairingProtocol? = nil, modern: Bool = true) -> (any PairingFile)? {
            PairingRecovery(preferred: preferred, recorded: recorded, isReset: false, supportsRemote: modern)
                .select { files[$0] }
        }

        let reset = PairingRecovery(preferred: .rppairing, recorded: .rppairing, isReset: true, supportsRemote: true)
        precondition(reset.select { _ in fatalError("Explicit reset must prevent recovery") } == nil)
        precondition(selection([:]) == nil)
        precondition(selection(both)?.mode == .rppairing)
        precondition(selection(both, preferred: .lockdown, recorded: .rppairing)?.mode == .lockdown)
        precondition(selection(both, recorded: .lockdown)?.mode == .lockdown)
        precondition(selection(both, modern: false)?.mode == .lockdown)
        precondition(selection([.rppairing: remote], modern: false) == nil)
        precondition(selection([.rppairing: remote], recorded: .lockdown)?.mode == .rppairing)
        precondition(selection([.lockdown: lockdown], preferred: .rppairing) == nil)
        precondition(selection([.rppairing: lockdown, .lockdown: remote]) == nil)
        precondition(selection([.rppairing: "bad", .lockdown: lockdown], recorded: .rppairing)?.mode == .lockdown)
        precondition(selection([.rppairing: "bad", .lockdown: lockdown], preferred: .rppairing) == nil)
        let mixed = try xml(rp.merging(ld) { value, _ in value })
        precondition(selection([.rppairing: mixed])?.mode == .rppairing)
        precondition(selection([.lockdown: mixed])?.mode == .lockdown)
        for badValue in ["", "   ", 123, Data()] as [Any] {
            var invalid = rp
            invalid["identifier"] = badValue
            let malformed = try xml(invalid)
            precondition(selection([.rppairing: malformed]) == nil)
        }
        for key in ["public_key", "private_key"] {
            var invalid = rp
            invalid[key] = Data()
            let empty = try xml(invalid)
            precondition(selection([.rppairing: empty]) == nil)
            invalid[key] = "not data"
            let wrongType = try xml(invalid)
            precondition(selection([.rppairing: wrongType]) == nil)
        }
        var incomplete = ld
        incomplete["HostID"] = nil
        let missing = try xml(incomplete)
        precondition(selection([.lockdown: missing]) == nil)
        var invalid = ld
        invalid["HostCertificate"] = Data()
        let emptyCertificate = try xml(invalid)
        precondition(selection([.lockdown: emptyCertificate]) == nil)
        let policy = PairingRecovery(preferred: nil, recorded: nil, isReset: false, supportsRemote: true)
        let loaded = try PairingFileParser.parse(content: remote, preferred: .rppairing).plist
        precondition(policy.matchesLoadedFile(mode: .rppairing, loaded: loaded) { both[$0] })
        precondition(!reset.matchesLoadedFile(mode: .rppairing, loaded: loaded) { both[$0] })
        precondition(!policy.matchesLoadedFile(mode: .lockdown, loaded: loaded) { both[$0] })
        let changed = try xml(rp.merging(["identifier": "replacement"]) { _, new in new })
        precondition(!policy.matchesLoadedFile(mode: .rppairing, loaded: loaded) { _ in changed })

        try testMigration(policy: policy, reset: reset, mixed: mixed, changed: changed)
        print("Pairing recovery tests passed")
    }

    private static func testMigration(policy: PairingRecovery, reset: PairingRecovery,
                                      mixed: String, changed: String) throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }

        let old = folder.appendingPathComponent("legacy")
        func destination(_ mode: PairingProtocol) -> URL { folder.appendingPathComponent(mode.rawValue) }

        try "malformed".write(to: old, atomically: true, encoding: .utf8)
        try policy.migrateLegacyFile(at: old, destination: destination)
        precondition(fm.fileExists(atPath: old.path))
        try mixed.write(to: old, atomically: true, encoding: .utf8)
        try reset.migrateLegacyFile(at: old, destination: destination)
        precondition(fm.fileExists(atPath: old.path) && !fm.fileExists(atPath: destination(.rppairing).path))
        try policy.migrateLegacyFile(at: old, destination: destination)
        precondition(!fm.fileExists(atPath: old.path))
        for mode in [PairingProtocol.rppairing, .lockdown] {
            let saved = try String(contentsOf: destination(mode), encoding: .utf8)
            precondition(PairingRecovery.validated(saved, for: mode) != nil)
        }

        try mixed.write(to: old, atomically: true, encoding: .utf8)
        try changed.write(to: destination(.rppairing), atomically: true, encoding: .utf8)
        try policy.migrateLegacyFile(at: old, destination: destination)
        let preserved = try String(contentsOf: destination(.rppairing), encoding: .utf8)
        precondition(fm.fileExists(atPath: old.path) && preserved == changed)

        do {
            try policy.migrateLegacyFile(at: old) { _ in folder.appendingPathComponent("missing/subfolder") }
            fatalError("Expected an unavailable destination")
        } catch {
            precondition(fm.fileExists(atPath: old.path))
        }
    }
}
