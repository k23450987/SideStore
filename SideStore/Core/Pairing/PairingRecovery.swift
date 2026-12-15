import Foundation
import MinimuxerCommon

/// A disk candidate is not an active pairing until the device has accepted it.
struct PairingRecovery {
    let preferred: PairingProtocol?
    let recorded: PairingProtocol?
    let isReset: Bool
    let supportsRemote: Bool

    func select(read: (PairingProtocol) -> String?) -> (any PairingFile)? {
        guard !isReset else { return nil }
        var modes: [PairingProtocol] = supportsRemote ? [.rppairing, .lockdown] : [.lockdown]
        if let preferred, preferred != .unknown {
            // Never silently switch away from a protocol explicitly chosen in Settings.
            modes = modes.filter { $0 == preferred }
        } else if let recorded, let index = modes.firstIndex(of: recorded) {
            modes.swapAt(0, index)
        }
        for mode in modes {
            if let contents = read(mode), let file = Self.validated(contents, for: mode) {
                return file
            }
        }
        return nil
    }

    /// Re-read the selection after the handshake in case the user reset or replaced it.
    func matchesLoadedFile(mode: PairingProtocol, loaded: [String: any Sendable],
                           read: (PairingProtocol) -> String?) -> Bool {
        guard let selected = select(read: read), selected.mode == mode else { return false }
        return NSDictionary(dictionary: selected.plist).isEqual(NSDictionary(dictionary: loaded))
    }

    /// Only retire the old file once every migrated protocol has a verified copy.
    func migrateLegacyFile(at source: URL, destination: (PairingProtocol) -> URL) throws {
        let fm = FileManager.default
        guard !isReset, fm.fileExists(atPath: source.path) else { return }
        let contents = try String(contentsOf: source, encoding: .utf8)
        let files = [PairingProtocol.rppairing, .lockdown].compactMap { Self.validated(contents, for: $0) }
        guard !files.isEmpty else { return }

        var allCopied = true
        for file in files {
            let url = destination(file.mode)
            if !fm.fileExists(atPath: url.path) {
                try file.rawData.write(to: url, options: .withoutOverwriting)
            }
            let copy = try String(contentsOf: url, encoding: .utf8)
            guard let saved = Self.validated(copy, for: file.mode),
                  NSDictionary(dictionary: saved.plist).isEqual(NSDictionary(dictionary: file.plist)) else {
                allCopied = false
                continue
            }
        }
        if allCopied, try String(contentsOf: source, encoding: .utf8) == contents {
            try fm.removeItem(at: source)
        }
    }

    static func validated(_ contents: String, for mode: PairingProtocol) -> (any PairingFile)? {
        guard let file = try? PairingFileParser.parse(content: contents, preferred: mode),
              file.mode == mode else { return nil }

        // The pinned parser checks key presence but also accepts empty and mistyped values.
        let textKeys: [String]
        let dataKeys: [String]
        switch mode {
        case .rppairing:
            textKeys = ["identifier"]
            dataKeys = ["private_key", "public_key"]
        case .lockdown:
            textKeys = ["UDID", "SystemBUID", "HostID", "WiFiMACAddress"]
            dataKeys = ["HostCertificate", "DeviceCertificate", "RootCertificate",
                        "HostPrivateKey", "RootPrivateKey", "EscrowBag"]
        case .unknown:
            return nil
        }
        for key in textKeys {
            guard let text = file.plist[key] as? String,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        }
        for key in dataKeys {
            guard let data = file.plist[key] as? Data, !data.isEmpty else { return nil }
        }
        return file
    }
}
