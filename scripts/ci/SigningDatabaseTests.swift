import CoreData
import Foundation

/// Use SQLite and the actual model files, with generic managed objects so the
/// macOS runner doesn't have to launch UIKit or contact a developer account.
@main
struct SigningDatabaseTests {
    static let ids = (0..<5).map { SigningAccountID(accountID: "account\($0)", teamID: "TEAM\($0)") }

    static func main() throws {
        let arguments = CommandLine.arguments
        precondition(arguments.count == 4)
        let modelURL = URL(fileURLWithPath: arguments[2])
        let database = URL(fileURLWithPath: arguments[3])
        guard let model = NSManagedObjectModel(contentsOf: modelURL) else {
            fatalError("Could not open the compiled SideStore data model")
        }
        for entity in model.entities {
            entity.managedObjectClassName = NSStringFromClass(NSManagedObject.self)
        }
        // This test never writes transformable attributes.
        ValueTransformer.setValueTransformer(NSSecureUnarchiveFromDataTransformer(),
                                             forName: NSValueTransformerName(rawValue: "ALTSecureValueTransformer"))

        func open(_ body: (NSManagedObjectContext) throws -> Void) throws {
            let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
            let store = try coordinator.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil,
                                                           at: database, options: nil)
            let context = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
            context.persistentStoreCoordinator = coordinator
            try body(context)
            if context.hasChanges { try context.save() }
            context.reset()
            try coordinator.remove(store)
        }

        switch arguments[1] {
        case "seed":
            precondition(!FileManager.default.fileExists(atPath: database.path))
            try open { context in
                addAccount(0, in: context)
                addApp("host", signedID: "host.TEAM0", team: nil, in: context)
                addApp("legacy", signedID: "legacy.TEAM0", team: nil, in: context)
            }
            print("Created single-account SQLite fixture using the personal build 9 model.")
        case "upgrade":
            precondition(FileManager.default.fileExists(atPath: database.path))
            var directory = SigningDirectory(primary: ids[0])
            try open { context in
                try verify(context, directory: directory)
                for index in 1..<ids.count {
                    directory = try directory.adding(ids[index], reconnecting: nil)
                    addAccount(index, in: context)
                }
            }
            let data = try JSONEncoder().encode(directory)
            let restored = try JSONDecoder().decode(SigningDirectory.self, from: data)
            try restored.validate()
            try open { try verify($0, directory: restored) }
            print("Reopened the store with the IPA model. Original primary, legacy apps and four additional teams passed.")
        default:
            fatalError("Expected seed or upgrade")
        }
    }

    static func addAccount(_ index: Int, in context: NSManagedObjectContext) {
        let id = ids[index]
        let account = NSEntityDescription.insertNewObject(forEntityName: "Account", into: context)
        account.setValuesForKeys(["identifier": id.accountID, "appleID": id.accountID, "firstName": "Test", "lastName": "User"])
        let team = NSEntityDescription.insertNewObject(forEntityName: "Team", into: context)
        team.setValuesForKeys(["identifier": id.teamID, "name": id.teamID])
        team.setValue(account, forKey: "account")
        if index == 0 {
            account.setValue(true, forKey: "isActiveAccount")
            team.setValue(true, forKey: "isActiveTeam")
        }
        // Custom IDs deliberately lack a team suffix. The database relationship
        // must survive a cold launch for these apps to refresh correctly.
        addApp("app\(index)", signedID: "custom.app\(index)", team: team, in: context)
    }

    static func addApp(_ name: String, signedID: String, team: NSManagedObject?, in context: NSManagedObjectContext) {
        let app = NSEntityDescription.insertNewObject(forEntityName: "InstalledApp", into: context)
        app.setValuesForKeys(["bundleIdentifier": name, "resignedBundleIdentifier": signedID,
                              "version": "1.0", "name": name])
        app.setValuesForKeys(["installedDate": Date(), "refreshedDate": Date(), "expirationDate": Date()])
        app.setValue(team, forKey: "team")
    }

    static func verify(_ context: NSManagedObjectContext, directory: SigningDirectory) throws {
        for (entity, flag, expected) in [("Account", "isActiveAccount", ids[0].accountID), ("Team", "isActiveTeam", ids[0].teamID)] {
            let rows = try context.fetch(NSFetchRequest<NSManagedObject>(entityName: entity))
            precondition(rows.count == directory.accounts.count)
            let active = rows.filter { $0.value(forKey: flag) as? Bool == true }
            precondition(active.count == 1 && active[0].value(forKey: "identifier") as? String == expected)
        }
        let apps = try context.fetch(NSFetchRequest<NSManagedObject>(entityName: "InstalledApp"))
        precondition(apps.count == directory.accounts.count + 2)
        for app in apps {
            let bundleID = app.value(forKey: "bundleIdentifier") as! String
            let team = app.value(forKey: "team") as? NSManagedObject
            let account = team?.value(forKey: "account") as? NSManagedObject
            let owner = try directory.owner(isSideStore: bundleID == "host",
                                            teamID: team?.value(forKey: "identifier") as? String,
                                            accountID: account?.value(forKey: "identifier") as? String,
                                            legacyProfileTeam: nil,
                                            resignedID: app.value(forKey: "resignedBundleIdentifier") as! String)
            let expected = bundleID.hasPrefix("app") ? Int(bundleID.dropFirst(3))! : 0
            precondition(owner == ids[expected] && app.value(forKey: "isActive") as? Bool == true)
        }
    }
}
