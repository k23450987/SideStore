import Foundation

func signingText(_ key: String) -> String {
    NSLocalizedString(key, tableName: "SigningAccounts", comment: "")
}

struct SigningAccountID: Codable, Hashable, Sendable {
    let accountID: String
    let teamID: String

    var sessionKey: String { Self.sessionKey(teamID: teamID) }
    static func sessionKey(teamID: String) -> String { "additional_session_" + teamID }
    var isValid: Bool { !accountID.isEmpty && !teamID.isEmpty }
}

enum SigningAccountError: LocalizedError, Equatable {
    case limit, duplicate, wrongAccount, primaryChanged, personalTeamRequired
    case missingOwner, reconnect, wrongProfile, changedCertificate, unsupportedOperation
    case busy, inUse, duplicateApp, invalidDirectory, signInRejected

    var errorDescription: String? {
        switch self {
        case .limit: return signingText("SideStore supports up to five accounts, including the primary account.")
        case .duplicate: return signingText("This Apple account or team is already configured. Use Sign In Again to reconnect it.")
        case .wrongAccount: return signingText("The Apple account or team does not match the selected account.")
        case .primaryChanged: return signingText("Sign in with the original primary account and team to use these signing accounts.")
        case .personalTeamRequired: return signingText("Additional accounts require a free personal team.")
        case .missingOwner: return signingText("Cannot identify the original signing account. Check the app’s team in Settings → Signing Accounts.")
        case .reconnect: return signingText("Reconnect this app’s signing account in Settings → Signing Accounts.")
        case .wrongProfile: return signingText("The profile does not match the app, team or signing certificate.")
        case .changedCertificate: return signingText("The original certificate is unavailable. Re-sign this app with its original account before refreshing.")
        case .unsupportedOperation: return signingText("This operation is unavailable for apps signed by additional accounts.")
        case .busy: return signingText("A signing or refresh operation is already in progress. Try again when it finishes.")
        case .inUse: return signingText("Remove this account’s apps first, or sign out to keep their account assignments.")
        case .duplicateApp: return signingText("Multiple installed apps have the same bundle ID. Refresh them individually.")
        case .invalidDirectory: return signingText("Cannot read the signing account list. No signing account was changed.")
        case .signInRejected: return signingText("Apple rejected sign-in (-20970). Your existing accounts are unchanged. Avoid repeated attempts and keep your primary account signed in.")
        }
    }
}

/// Only identifiers are stored in preferences. Account email and app ownership
/// stay in the existing Account → Team → InstalledApp relationships.
struct SigningDirectory: Codable, Equatable, Sendable {
    static let limit = 5
    let primary: SigningAccountID
    private(set) var additional: [SigningAccountID] = []

    var accounts: [SigningAccountID] { [primary] + additional }
    var canAdd: Bool { accounts.count < Self.limit }

    func validate() throws {
        let ids = accounts
        guard ids.count <= Self.limit, ids.allSatisfy(\.isValid),
              Set(ids.map(\.accountID)).count == ids.count,
              Set(ids.map(\.teamID)).count == ids.count else {
            throw SigningAccountError.invalidDirectory
        }
    }

    func adding(_ candidate: SigningAccountID, reconnecting expected: SigningAccountID?) throws -> Self {
        guard candidate.isValid else { throw SigningAccountError.wrongAccount }
        if let expected {
            guard candidate == expected, additional.contains(expected) else { throw SigningAccountError.wrongAccount }
            return self
        }
        guard !accounts.contains(where: { $0.accountID == candidate.accountID || $0.teamID == candidate.teamID }) else {
            throw SigningAccountError.duplicate
        }
        guard canAdd else { throw SigningAccountError.limit }
        var next = self
        next.additional.append(candidate)
        return next
    }

    func removing(_ account: SigningAccountID, hasInstalledApps: Bool) throws -> Self {
        guard additional.contains(account) else { throw SigningAccountError.wrongAccount }
        guard !hasInstalledApps else { throw SigningAccountError.inUse }
        var next = self
        next.additional.removeAll { $0 == account }
        return next
    }

    /// A removed, disconnected or unrecognized owner must never fall back to primary.
    func owner(isSideStore: Bool, teamID: String?, accountID: String?,
               legacyProfileTeam: String?, resignedID: String) throws -> SigningAccountID {
        if isSideStore { return primary }
        let team = teamID ?? legacyProfileTeam
        let match: SigningAccountID?
        if let team {
            match = accounts.first { $0.teamID == team }
        } else {
            let matches = accounts.filter { resignedID.hasSuffix("." + $0.teamID) }
            match = matches.count == 1 ? matches[0] : nil
        }
        guard let match, accountID == nil || match.accountID == accountID else {
            throw SigningAccountError.missingOwner
        }
        return match
    }
}

/// Only one user action may own the device-wide cellular switch at a time.
/// The apps within that action still prepare their profiles concurrently.
final class SigningOperationGate: @unchecked Sendable {
    static let shared = SigningOperationGate()
    private let lock = NSLock()
    private var activePipelines = 0
    private var editingAccounts = false
    private var exclusivePipeline = false

    func beginPipeline(exclusive: Bool) throws {
        try lock.withLock {
            guard !editingAccounts, !exclusivePipeline, !exclusive || activePipelines == 0 else { throw SigningAccountError.busy }
            exclusivePipeline = exclusive
            activePipelines += 1
        }
    }

    func endPipeline() {
        lock.withLock {
            activePipelines -= 1
            exclusivePipeline = false
        }
    }

    func beginEditing() throws {
        try lock.withLock {
            guard !editingAccounts, activePipelines == 0 else { throw SigningAccountError.busy }
            editingAccounts = true
        }
    }

    func endEditing() { lock.withLock { editingAccounts = false } }
}

struct SigningProfileRequirement {
    let teamID: String
    let bundleID: String
    let certificateSerial: String

    func validate(profileTeam: String, profileBundle: String, profileSerials: [String]) throws {
        guard !certificateSerial.isEmpty, teamID == profileTeam, bundleID == profileBundle,
              profileSerials.contains(where: { $0.caseInsensitiveCompare(certificateSerial) == .orderedSame }) else {
            throw SigningAccountError.wrongProfile
        }
    }
}

/// Cache successes and failures for this batch only. Next refresh can retry a
/// previously signed-out account without impacting any other account.
struct SigningResourceCache<Value> {
    private var results = [SigningAccountID: Result<Value, Error>]()

    mutating func value(for id: SigningAccountID, load: () throws -> Value) throws -> Value {
        if let result = results[id] { return try result.get() }
        let result = Result(catching: load)
        results[id] = result
        return try result.get()
    }
}
