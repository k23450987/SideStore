import Foundation

/// A display snapshot. Core Data's AppID.identifier is unique across the entire
/// store, so secondary accounts must not populate the primary App ID cache.
struct SigningAppIDList: Sendable {
    struct Entry: Sendable {
        let identifier: String
        let name: String
        let bundleIdentifier: String
        let expirationDate: Date?
    }

    enum Status: Sendable {
        case loading, ready, signedOut, unavailable
    }

    let owner: SigningAccountID
    let free: Bool
    private(set) var entries: [Entry] = []
    private(set) var status: Status = .loading

    var remaining: Int? {
        free && status == .ready ? max(0, 10 - entries.count) : nil
    }

    init(owner: SigningAccountID, free: Bool, connected: Bool) {
        self.owner = owner
        self.free = free
        if !connected { status = .signedOut }
    }

    mutating func update(_ values: [Entry], for account: SigningAccountID, cached: Bool = false) throws {
        guard owner == account else { throw SigningAccountError.wrongAccount }
        guard status != .signedOut else { throw SigningAccountError.reconnect }
        var seen = Set<String>()
        entries = values.filter { seen.insert($0.identifier).inserted }.sorted {
            if $0.name == $1.name { return $0.bundleIdentifier < $1.bundleIdentifier }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        status = cached ? .loading : .ready
    }

    mutating func markUnavailable() {
        if status != .signedOut { status = .unavailable }
    }
}

extension SigningDirectory {
    func appIDOwners(selected: SigningAccountID?) throws -> [SigningAccountID] {
        try validate()
        guard let selected else { return accounts }
        guard accounts.contains(selected) else { throw SigningAccountError.wrongAccount }
        return [selected]
    }
}

/// Presentation only. Never use the abbreviated address to select a signing account.
struct SigningAppSummary {
    let account: String
    let version: String
    let appIDs: String

    init(account: String, version: String, isSideStore: Bool, appIDCount: Int) {
        self.account = account
        // Personal builds use <version>-<YYYYMMDD>.<run>+<commit>.
        let short = isSideStore ? version.replacingOccurrences(
            of: #"^([0-9]+(?:[.][0-9]+)*)-[0-9]{8}[.]([0-9]+)[+][0-9a-fA-F]+$"#,
            with: "$1 ($2)", options: .regularExpression
        ) : version
        self.version = short.lowercased().hasPrefix("v") ? short : "v" + short
        self.appIDs = appIDCount == 1 ? signingText("1 App ID") : String(format: signingText("%d App IDs"), appIDCount)
    }

    static func accountLabels(for emails: [String: String]) -> [String: String] {
        let names = emails.mapValues { String($0.prefix { $0 != "@" }) }
        let groups = Dictionary(grouping: names.values, by: { $0.lowercased() })
        var labels = emails
        for (id, name) in names {
            // Keep the domain if shortening would make two accounts look identical.
            if !name.isEmpty, name.caseInsensitiveCompare(signingText("Primary")) != .orderedSame,
               groups[name.lowercased()]?.count == 1 {
                labels[id] = name
            }
        }
        return labels
    }
}
