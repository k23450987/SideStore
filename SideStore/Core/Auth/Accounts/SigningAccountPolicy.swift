import Foundation

func signingText(_ key: String) -> String {
    NSLocalizedString(key, tableName: "SigningAccounts", comment: "")
}

struct SigningAccountID: Codable, Hashable, Sendable {
    let accountID: String
    let teamID: String

    static func sessionKey(teamID: String, generation: UUID) -> String {
        "additional_session_\(teamID)_\(generation)"
    }
    var isValid: Bool { !accountID.isEmpty && !teamID.isEmpty }
}

enum SigningAccountError: LocalizedError, Equatable {
    case limit, duplicate, wrongAccount, primaryChanged, unsupportedTeam
    case missingOwner, reconnect, wrongProfile, changedCertificate, unsupportedOperation
    case busy, inUse, duplicateApp, invalidDirectory, signInRejected

    var errorDescription: String? {
        switch self {
        case .limit: return signingText("SideStore supports up to five accounts, including the primary account.")
        case .duplicate: return signingText("This Apple account or team is already configured. Use Sign In Again to reconnect it.")
        case .wrongAccount: return signingText("The Apple account or team does not match the selected account.")
        case .primaryChanged: return signingText("Sign in with the original primary account and team to refresh SideStore and its apps.")
        case .unsupportedTeam: return signingText("Select a personal, individual or organization team with access to developer services.")
        case .missingOwner: return signingText("Cannot identify the original signing account. Check the app’s team in Settings.")
        case .reconnect: return signingText("Reconnect this app’s signing account in Settings.")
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

/// A reconnect must never silently choose another team from the same Apple account.
enum SigningTeamSelection: Equatable {
    case use(String)
    case ask

    static func choose(accountID: String, teamIDs: [String], reconnecting: SigningAccountID?) throws -> Self {
        if let original = reconnecting {
            guard original.accountID == accountID, teamIDs.contains(original.teamID) else {
                throw SigningAccountError.wrongAccount
            }
            return .use(original.teamID)
        }
        guard let first = teamIDs.first else { throw SigningAccountError.unsupportedTeam }
        return teamIDs.count == 1 ? .use(first) : .ask
    }
}

enum SigningSessionStatus: Equatable, Sendable {
    case unchecked, connected, verificationFailed, signInRequired, signedOut

    var canAttempt: Bool { self != .signedOut && self != .signInRequired }
}

/// Each login gets a fresh object. A late response from a previous session
/// can only update its old object, even when the team ID has not changed.
final class SigningSessionCheck: @unchecked Sendable {
    let generation = UUID()
    private let lock = NSLock()
    private var result: SigningSessionStatus = .unchecked
    private var checkedAt: TimeInterval = 0

    var status: SigningSessionStatus { lock.withLock { result } }

    func needsCheck(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        lock.withLock {
            switch result {
            case .unchecked: return true
            case .connected: return now - checkedAt >= 300
            case .verificationFailed: return now - checkedAt >= 30
            case .signInRequired, .signedOut: return false
            }
        }
    }

    func record(_ status: SigningSessionStatus, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.withLock {
            // Multiple apps may be finishing in a different order on the same team.
            guard result.canAttempt || status == .signedOut else { return }
            result = status
            checkedAt = now
        }
    }
}

final class SigningSessionChecks: @unchecked Sendable {
    static let shared = SigningSessionChecks()
    private let lock = NSLock()
    private var entries = [SigningAccountID: SigningSessionCheck]()

    func session(for id: SigningAccountID) -> SigningSessionCheck {
        lock.withLock {
            if let existing = entries[id] { return existing }
            let check = SigningSessionCheck()
            entries[id] = check
            return check
        }
    }

    func reset(_ id: SigningAccountID) {
        lock.withLock { entries.removeValue(forKey: id)?.record(.signedOut) }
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
