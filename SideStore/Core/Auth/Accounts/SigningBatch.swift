import CoreData
import Foundation
import SideSign

/// One portal cache and certificate per team, with a single device-wide queue
/// for the prepared profiles. No operation changes the foreground Apple ID.
struct AppSigner {
    let team: ALTTeam
    let portal: DeveloperPortalProxy
    let certificate: ALTCertificate?
    let additionalID: SigningAccountID?
    var isAdditional: Bool { additionalID != nil }
    let cache = SigningPortalCache()
}

struct SigningAssignment {
    let signer: AppSigner
    let existingBundleID: String?
    var pendingInstall: SigningBatch?
}

actor SigningBatch {
    private let primary: AppSigner
    private let directory: SigningDirectory?
    private var additional = SigningResourceCache<AppSigner>()

    init() async throws {
        let team = try await AuthManager.shared.getAuthenticatedTeam()
        primary = AppSigner(team: team, portal: .shared,
                            certificate: CertificateManager.shared.activeCertificate?.certificate,
                            additionalID: nil)
        if SigningAccounts.configured {
            let directory = try await SigningAccounts.currentDirectory()
            guard directory.primary.teamID == team.identifier else { throw SigningAccountError.primaryChanged }
            self.directory = directory
        } else {
            directory = nil
        }
    }

    func resolve(_ operation: AppOperation, updating appID: NSManagedObjectID?,
                 handler: PipelineExecutionHandler, in context: NSManagedObjectContext) async throws -> SigningAssignment {
        let usePrimary = SigningAssignment(signer: primary, existingBundleID: nil)
        guard let directory else { return usePrimary }
        switch operation {
        case .deleteApp, .removeApp, .removeDeactivatedApp:
            // These operate on an exact installed ID and require no signing credentials.
            return usePrimary
        default: break
        }

        // Raw download links have only a filename until the IPA is unpacked.
        // It must never select a signing team or match an existing app.
        if case .install = operation, (operation.app as? AnyApp)?.isBundleIdentifierPlaceholder == true {
            return SigningAssignment(signer: primary, existingBundleID: nil, pendingInstall: self)
        }

        let bundleID = operation.bundleIdentifier
        if bundleID.isAltStoreAppID || (operation.app as? ALTApplication)?.isAltStoreApp == true {
            return usePrimary
        }

        let objectID = appID ?? (operation.app as? InstalledApp)?.objectID
        let existing = try await context.perform { () -> (SigningAccountID, String)? in
            let installed: InstalledApp
            if let objectID {
                guard let app = try context.existingObject(with: objectID) as? InstalledApp, !app.isDeleted else {
                    throw SigningAccountError.missingOwner
                }
                installed = app
            } else {
                let request = InstalledApp.fetchRequest()
                request.predicate = NSPredicate(format: "bundleIdentifier == %@ OR customBundleIdentifier == %@ OR resignedBundleIdentifier == %@",
                                                bundleID, bundleID, bundleID)
                request.fetchLimit = 2
                let matches = try context.fetch(request)
                guard matches.count <= 1 else { throw SigningAccountError.duplicateApp }
                guard let match = matches.first else { return nil }
                installed = match
            }
            return (try directory.owner(of: installed), installed.resignedBundleIdentifier)
        }

        let id: SigningAccountID
        if let existing {
            id = existing.0
        } else {
            guard case .install = operation else { throw SigningAccountError.missingOwner }
            let accounts = try await SigningAccounts.accounts(in: directory)
            id = try await handler.chooseSigningAccount(for: bundleID, accounts: accounts)
        }
        try Task.checkCancellation()
        if id == directory.primary { return usePrimary }
        guard directory.additional.contains(id) else { throw SigningAccountError.wrongAccount }
        switch operation {
        case .backup, .restore:
            throw SigningAccountError.unsupportedOperation
        case .activate, .deactivate:
            guard UserDefaults.standard.isLegacyDeactivationSupported else {
                throw SigningAccountError.unsupportedOperation
            }
        default: break
        }
        let signer = try additional.value(for: id) {
            guard let record = try SigningVault.load(id), let authorization = record.authorization else {
                throw SigningAccountError.reconnect
            }
            let team = ALTTeam(identifier: id.teamID, name: id.teamID, type: .free)
            return AppSigner(team: team, portal: DeveloperPortalProxy(team: team, authorization: authorization),
                             certificate: try record.signingCertificate(), additionalID: id)
        }
        return SigningAssignment(signer: signer, existingBundleID: existing?.1)
    }
}
