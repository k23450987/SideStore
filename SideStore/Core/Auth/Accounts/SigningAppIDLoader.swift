import CoreData
import SideSign

enum SigningAppIDLoader {
    typealias Entry = SigningAppIDList.Entry

    static func cachedPrimary(_ owner: SigningAccountID) async throws -> [Entry] {
        try await DatabaseManager.shared.persistentContainer.performBackgroundTask { context in
            guard let team = DatabaseManager.shared.activeTeam(in: context),
                  team.identifier == owner.teamID, team.account?.identifier == owner.accountID else {
                throw SigningAccountError.primaryChanged
            }
            let request = AppID.fetchRequest()
            request.predicate = NSPredicate(format: "%K == %@", #keyPath(AppID.team), team)
            return try context.fetch(request).map {
                Entry(identifier: $0.identifier, name: $0.name, bundleIdentifier: $0.bundleIdentifier,
                      expirationDate: $0.expirationDate)
            }
        }
    }

    static func fetch(for account: SigningAccountInfo) async throws -> [Entry] {
        let directory = try await SigningAccounts.currentDirectory()
        guard account.id.teamID == account.team.identifier, directory.accounts.contains(account.id),
              account.isPrimary == (directory.primary == account.id) else { throw SigningAccountError.wrongAccount }
        guard account.connected else { throw SigningAccountError.reconnect }
        try Task.checkCancellation()
        if account.isPrimary {
            // Keep the existing primary cache and My Apps quota up to date.
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                AppManager.shared.syncAppIDs { continuation.resume(with: $0) }
            }
            return try await cachedPrimary(account.id)
        }

        guard let authorization = try SigningVault.load(account.id)?.authorization else {
            throw SigningAccountError.reconnect
        }
        let team = account.team
        let values = try await TaskChainCoalescer.shared.coalesce(key: "fetch_app_ids_\(team.identifier)") {
            let portal = DeveloperPortalProxy(team: team, authorization: authorization)
            return try await portal.fetchAppIDs(team: team)
        }
        return values.map {
            Entry(identifier: $0.identifier, name: $0.name, bundleIdentifier: $0.bundleIdentifier,
                  expirationDate: $0.expirationDate)
        }
    }
}
