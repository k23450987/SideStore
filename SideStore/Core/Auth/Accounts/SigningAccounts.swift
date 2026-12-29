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

    func session() async throws -> ALTAppleAPISession {
        let anisette = try await AnisetteProvider.fetch()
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
        guard var record = try load(id) else { return }
        record.authorization = nil
        try save(record)
    }

    static func remove(_ id: SigningAccountID) throws {
        try storage.remove(id.teamID)
    }

    static func clear() throws { try storage.removeAll() }
}

struct SigningAccountInfo: Sendable {
    let id: SigningAccountID
    let team: ALTTeam
    let email: String
    let apps: [String]
    let connected: Bool
    let isPrimary: Bool
}

struct AdditionalSignIn {
    let directory: SigningDirectory
    let reconnecting: SigningAccountID?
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

    static func currentDirectory() async throws -> SigningDirectory {
        let primary = try await DatabaseManager.shared.persistentContainer.performBackgroundTask { context -> SigningAccountID in
            guard let team = DatabaseManager.shared.activeTeam(in: context),
                  let account = team.account, account.isActiveAccount else { throw OperationError.notAuthenticated }
            return SigningAccountID(accountID: account.identifier, teamID: team.identifier)
        }
        let directory = try savedDirectory() ?? SigningDirectory(primary: primary)
        guard directory.primary == primary else { throw SigningAccountError.primaryChanged }
        try directory.validate()
        return directory
    }

    /// Old account exports contain an email address, not a stable team ID.
    /// Reject a different account before the legacy importer signs everyone out.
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

    static func accounts(in directory: SigningDirectory) async throws -> [SigningAccountInfo] {
        try await DatabaseManager.shared.persistentContainer.performBackgroundTask { context in
            // The account list and removal guard must recognize the same
            // older installations that a refresh would route to this team.
            let installed: [InstalledApp] = try context.fetch(InstalledApp.fetchRequest())
            var names = [SigningAccountID: [String]]()
            for app in installed {
                if let owner = try? directory.owner(of: app) {
                    names[owner, default: []].append(app.name)
                }
            }
            return try directory.accounts.map { id in
                let predicate = NSPredicate(format: "identifier == %@", id.teamID)
                let team = Team.first(satisfying: predicate, in: context)
                let primary = id == directory.primary
                guard team?.account?.identifier == id.accountID || team == nil else {
                    throw SigningAccountError.wrongAccount
                }
                let connected = primary ? AuthManager.shared.isAuthenticated :
                    (try? SigningVault.load(id)?.authorization) != nil
                return SigningAccountInfo(
                    id: id,
                    team: ALTTeam(identifier: id.teamID, name: team?.name ?? id.teamID, type: team?.type ?? .unknown),
                    email: team?.account?.appleID ?? id.teamID,
                    apps: names[id, default: []].sorted(),
                    connected: connected && team != nil, isPrimary: primary
                )
            }
        }
    }

    static func store(_ record: AdditionalSigningRecord, in directory: SigningDirectory) throws {
        let data = try JSONEncoder().encode(directory)
        try SigningVault.save(record)
        UserDefaults.standard.set(data, forKey: directoryKey)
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
