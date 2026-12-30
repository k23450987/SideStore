import Foundation
import CoreData
private import KeychainAccess
import SideSign
import UIKit

/// A snapshot of just the authorization returned by interactive Apple login.
/// The device's Anisette data is always obtained at request time.
struct PortalAuthorization: Codable, Sendable {
    let dsid: String
    let token: String

    init(session: ALTAppleAPISession) throws {
        guard !session.dsid.isEmpty, !session.authToken.isEmpty else { throw OperationError.notAuthenticated }
        dsid = session.dsid
        token = session.authToken
    }

    func session(signIn: AnisetteProvider.SignIn? = nil) async throws -> ALTAppleAPISession {
        let anisette: ALTAnisetteData
        if let signIn {
            anisette = try await signIn.fetch()
        } else {
            anisette = try await AnisetteProvider.fetch()
        }
        let version = await AnisetteConfigManager.shared.resolvedXcodeVersion()
        return ALTAppleAPISession(dsid: dsid, authToken: token, anisetteData: anisette, xcodeVersion: version)
    }
}

struct AdditionalSigningRecord: Codable {
    let owner: SigningAccountID
    var authorization: PortalAuthorization?
    let certificate: Data

    func signingCertificate() throws -> ALTCertificate {
        try CertificateManager.parse(certificate, password: nil)
    }
}

/// Keep additional credentials off iCloud and out of the legacy account exporter.
/// Replace one account atomically, without ever swapping the active Keychain slots.
enum SigningVault {
    private static var storage: KeychainAccess.Keychain {
        KeychainAccess.Keychain(service: Bundle.Info.appbundleIdentifier + ".additionalSigningAccounts")
            .accessibility(.afterFirstUnlockThisDeviceOnly)
            .synchronizable(false)
    }

    static func load(_ id: SigningAccountID) throws -> AdditionalSigningRecord? {
        guard let data = try storage.getData(id.teamID) else { return nil }
        let entry = try PropertyListDecoder().decode(AdditionalSigningRecord.self, from: data)
        guard entry.owner == id else { throw SigningAccountError.wrongAccount }
        return entry
    }

    static func save(_ entry: AdditionalSigningRecord) throws {
        try storage.set(PropertyListEncoder().encode(entry), key: entry.owner.teamID)
    }

    static func disconnect(_ id: SigningAccountID) throws {
        if var record = try load(id) {
            record.authorization = nil
            try save(record)
        }
        SigningSessionChecks.shared.reset(id)
    }

    static func remove(_ id: SigningAccountID) throws {
        try storage.remove(id.teamID)
        SigningSessionChecks.shared.reset(id)
    }

    static func clear() throws { try storage.removeAll() }
}

struct SigningAccountApp: Sendable {
    let objectID: NSManagedObjectID
    let name: String
    let expiration: Date
}

struct SigningAccountInfo: Sendable {
    let id: SigningAccountID
    let team: ALTTeam
    let email: String
    let apps: [SigningAccountApp]
    let session: SigningSessionCheck?
    let isPrimary: Bool

    var status: SigningSessionStatus { session?.status ?? .signedOut }
    var connected: Bool { status.canAttempt }

    func verifyIfNeeded() async {
        guard let session, session.needsCheck(), !Task.isCancelled else { return }
        do {
            let portal: DeveloperPortalProxy
            if isPrimary {
                portal = .shared
            } else {
                guard let authorization = try SigningVault.load(id)?.authorization else {
                    session.record(.signedOut)
                    return
                }
                portal = DeveloperPortalProxy(team: team, authorization: authorization, generation: session.generation)
            }
            _ = try await SigningAccounts.fetchCertificates(team: team, portal: portal, session: session)
        } catch {
            session.recordFailure(error)
        }
    }
}

extension SigningSessionCheck {
    /// Only explicit authorization failures warrant a new interactive login.
    /// A network error must never erase a user's sign-in or certificate.
    func recordFailure(_ error: Error, checking: Bool = true) {
        if error is CancellationError || (error as? URLError)?.code == .cancelled { return }
        switch error {
        case DeveloperPortalError.incorrectCredentials, DeveloperPortalError.requiresTwoFactorAuthentication,
             DeveloperPortalError.accountRepairRequired, OperationError.notAuthenticated:
            record(.signInRequired)
        case SideSign.ServerError.underlyingError(let code, _) where [401, 1100, -22406].contains(code):
            record(.signInRequired)
        default:
            if checking { record(.verificationFailed) }
        }
    }
}

struct AdditionalSignIn {
    let directory: SigningDirectory
    let reconnecting: SigningAccountID?
}

extension InstalledApp {
    var signingAppPolicy: ActiveAppPolicy {
        let policy = UserDefaults.standard.activeAppPolicy
        guard SigningAccounts.configured, let type = team?.type, type != .unknown else { return policy }
        return policy.forSigningTeam(free: type == .free, enforcesFreeLimit: ProcessInfo.processInfo.sparseRestorePatched)
    }
}

extension SigningDirectory {
    /// Run on the app's managed object context. Earlier personal builds may
    /// have a profile or a resigned ID but no Team relationship.
    func owner(of app: InstalledApp) throws -> SigningAccountID {
        let team = app.team
        return try owner(isSideStore: app.bundleIdentifier.isAltStoreAppID,
                         teamID: team?.identifier, accountID: team?.account?.identifier,
                         legacyProfileTeam: team == nil ? app.customProvisioningProfile?.teamIdentifier : nil,
                         resignedID: app.resignedBundleIdentifier)
    }
}

enum SigningAccounts {
    private static let directoryKey = "SideStore.SigningAccounts.v1"

    static var configured: Bool { UserDefaults.standard.object(forKey: directoryKey) != nil }

    static func savedDirectory() throws -> SigningDirectory? {
        guard configured else { return nil }
        guard let data = UserDefaults.standard.data(forKey: directoryKey),
              let directory = try? JSONDecoder().decode(SigningDirectory.self, from: data) else {
            throw SigningAccountError.invalidDirectory
        }
        try directory.validate()
        return directory
    }

    private static func activePrimary() async throws -> SigningAccountID? {
        try await DatabaseManager.shared.persistentContainer.performBackgroundTask { context -> SigningAccountID? in
            guard let team = DatabaseManager.shared.activeTeam(in: context) else { return nil }
            guard let account = team.account, account.isActiveAccount else { throw OperationError.notAuthenticated }
            return SigningAccountID(accountID: account.identifier, teamID: team.identifier)
        }
    }

    static func primaryForSignIn() async throws -> SigningAccountID? {
        if configured { return try await currentDirectory().primary }
        // A legacy single-account install may have no directory yet.
        guard AuthManager.shared.isAuthenticated else { return nil }
        return try await activePrimary()
    }

    static func currentDirectory() async throws -> SigningDirectory {
        let stored = try savedDirectory()
        let primary = try await activePrimary()
        // A signed-out primary still owns SideStore. Don't promote another team.
        if let stored {
            guard primary == nil || stored.primary == primary else { throw SigningAccountError.primaryChanged }
            return stored
        }
        guard let primary else { throw OperationError.notAuthenticated }
        let directory = SigningDirectory(primary: primary)
        try directory.validate()
        return directory
    }

    /// Settings and refresh can share an in-flight read. Never serve cached
    /// certificates to the actual certificate verification step.
    static func fetchCertificates(team: ALTTeam, portal: DeveloperPortalProxy,
                                  session: SigningSessionCheck?) async throws -> [ALTX509Certificate] {
        let generation = session?.generation.uuidString ?? "primary"
        do {
            let result = try await TaskChainCoalescer.shared.coalesce(key: "verify_certificates_\(team.identifier)_\(generation)") {
                try await portal.fetchCertificates(team: team)
            }
            session?.record(.connected)
            return result
        } catch {
            session?.recordFailure(error)
            if session?.status == .signInRequired { throw SigningAccountError.reconnect }
            throw error
        }
    }

    /// Old account exports contain an email address, not a stable team ID.
    /// Reject a different account before the legacy importer signs the primary out.
    static func validatePrimaryImport(email: String) async throws {
        guard let directory = try savedDirectory() else { return }
        try await DatabaseManager.shared.persistentContainer.performBackgroundTask { context in
            let predicate = NSPredicate(format: "identifier == %@", directory.primary.teamID)
            guard let account = Team.first(satisfying: predicate, in: context)?.account,
                  account.identifier == directory.primary.accountID,
                  !email.isEmpty, account.appleID.caseInsensitiveCompare(email) == .orderedSame else {
                throw SigningAccountError.primaryChanged
            }
        }
    }

    static func accounts(in directory: SigningDirectory, includeApps: Bool = true) async throws -> [SigningAccountInfo] {
        try await DatabaseManager.shared.persistentContainer.performBackgroundTask { context in
            // The account list and removal guard must recognize the same
            // older installations that a refresh would route to this team.
            let installed: [InstalledApp] = includeApps ? try context.fetch(InstalledApp.fetchRequest()) : []
            var apps = [SigningAccountID: [SigningAccountApp]]()
            for app in installed {
                if let owner = try? directory.owner(of: app) {
                    apps[owner, default: []].append(SigningAccountApp(
                        objectID: app.objectID, name: app.name, expiration: app.expirationDate
                    ))
                }
            }
            return try directory.accounts.map { id in
                let predicate = NSPredicate(format: "identifier == %@", id.teamID)
                let team = Team.first(satisfying: predicate, in: context)
                let primary = id == directory.primary
                guard team?.account?.identifier == id.accountID || team == nil else {
                    throw SigningAccountError.wrongAccount
                }
                let signedIn = primary
                    ? team?.isActiveTeam == true && team?.account?.isActiveAccount == true && AuthManager.shared.isAuthenticated
                    : (try? SigningVault.load(id)?.authorization) != nil
                return SigningAccountInfo(
                    id: id,
                    team: ALTTeam(identifier: id.teamID, name: team?.name ?? id.teamID, type: team?.type ?? .unknown),
                    email: team?.account?.appleID ?? id.teamID,
                    apps: apps[id, default: []].sorted {
                        if $0.expiration != $1.expiration { return $0.expiration < $1.expiration }
                        return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
                    },
                    session: signedIn && team != nil ? SigningSessionChecks.shared.session(for: id) : nil,
                    isPrimary: primary
                )
            }
        }
    }

    static func store(_ record: AdditionalSigningRecord, in directory: SigningDirectory) throws {
        let data = try JSONEncoder().encode(directory)
        try SigningVault.save(record)
        UserDefaults.standard.set(data, forKey: directoryKey)
        SigningSessionChecks.shared.reset(record.owner)
        SigningSessionChecks.shared.session(for: record.owner).record(.connected)
    }

    static func signOutPrimary(in directory: SigningDirectory, includingAdditional: Bool) async throws {
        try SigningOperationGate.shared.beginEditing()
        defer { SigningOperationGate.shared.endEditing() }
        guard try await currentDirectory() == directory else { throw SigningAccountError.wrongAccount }
        var firstError: Error?
        if includingAdditional {
            for id in directory.additional {
                do { try SigningVault.disconnect(id) }
                catch { if firstError == nil { firstError = error } }
            }
        }
        // Preserve the signing key and shared device data for future refreshes.
        await AuthManager.shared.signOut(keepCertificate: true)
        if let firstError { throw firstError }
    }

    static func disconnect(_ id: SigningAccountID, remove: Bool) async throws {
        try SigningOperationGate.shared.beginEditing()
        defer { SigningOperationGate.shared.endEditing() }
        let directory = try await currentDirectory()
        guard directory.additional.contains(id) else { throw SigningAccountError.wrongAccount }
        if remove {
            let accounts = try await accounts(in: directory)
            let hasApps = accounts.first(where: { $0.id == id })?.apps.isEmpty != true
            let next = try directory.removing(id, hasInstalledApps: hasApps)
            let data = try JSONEncoder().encode(next)
            try SigningVault.remove(id)
            if next.additional.isEmpty {
                UserDefaults.standard.removeObject(forKey: directoryKey)
            } else {
                UserDefaults.standard.set(data, forKey: directoryKey)
            }
        } else {
            try SigningVault.disconnect(id)
        }
    }

    @MainActor
    static func signIn(from presenter: UIViewController, reconnecting id: SigningAccountID?) async throws {
        try SigningOperationGate.shared.beginEditing()
        defer { SigningOperationGate.shared.endEditing() }
        let directory = try await currentDirectory()
        guard id != nil || directory.canAdd else { throw SigningAccountError.limit }
        let handler = SignInFlowHandler(presentingViewController: presenter)
        let context = StandaloneOperationContext(steps: .signIn,
            dbBackgroundContext: DatabaseManager.shared.persistentContainer.newBackgroundContext())
        let operation = try SignInOperation(
            context: context, signInHandler: handler, anisetteServerHandler: handler,
            skipResign: true, skipHowTos: true,
            additionalSignIn: AdditionalSignIn(directory: directory, reconnecting: id)
        )
        _ = try await operation.execute()
    }
}
