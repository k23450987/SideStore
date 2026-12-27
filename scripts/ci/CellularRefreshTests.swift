@main
struct CellularRefreshTests {
    enum TestError: Error { case profileRejected, saveFailed }

    struct Profile {
        let id: String
        let expiry: Int
    }

    static func main() async throws {
        let main = Profile(id: "app", expiry: 7)
        let widget = Profile(id: "widget", expiry: 4)
        let byID = ["custom.widget": widget, "custom": main]
        let profiles = RefreshProfiles(byID, mainBundleID: "custom", useMainProfile: false)!
        precondition(profiles.main.expiry == 7)
        precondition(profiles.profile(forExtension: "app.widget", customID: "custom.widget")?.expiry == 4)
        precondition(profiles.profile(forExtension: "custom.widget", customID: nil)?.expiry == 4)
        precondition(profiles.profile(forExtension: "app.missing", customID: nil) == nil)
        precondition(RefreshProfiles(byID, mainBundleID: "missing", useMainProfile: false) == nil)
        let shared = RefreshProfiles(["custom": main], mainBundleID: "custom", useMainProfile: true)!
        precondition(shared.profile(forExtension: "app.widget", customID: nil)?.expiry == 7)

        var events = [String]()
        var saved = [Int: Int]()
        var failed = [Int]()
        await refreshCellularBatch(
            Array(1...8),
            turnOffData: { events.append("off") },
            turnOnData: { events.append("on") },
            refresh: { app -> Int in
                try await profiles.install { profile in
                    events.append("\(app).\(profile.id)")
                    if app == 4 && profile.id == "widget" { throw TestError.profileRejected }
                }
                if app == 6 { throw TestError.saveFailed }
                saved[app] = profiles.main.expiry
                return app
            },
            completed: { app, result in
                switch result {
                case .success(let id): precondition(id == app && saved[id] == 7)
                case .failure: failed.append(app)
                }
            }
        )
        precondition(events == ["off"] + (1...8).flatMap { ["\($0).app", "\($0).widget"] } + ["on"])
        precondition(failed == [4, 6] && saved.keys.sorted() == [1, 2, 3, 5, 7, 8])

        // Cancel after one success. Unstarted apps must not be installed or reported as successes.
        await Task {
            var events = [String]()
            await refreshCellularBatch(
                [1, 2, 3],
                turnOffData: { events.append("off") },
                turnOnData: { events.append("on") },
                refresh: { app -> Int in
                    events.append("installed \(app)")
                    return app
                },
                completed: { app, result in
                    switch result {
                    case .success:
                        events.append("success \(app)")
                        withUnsafeCurrentTask { $0?.cancel() }
                    case .failure(let error):
                        precondition(error is CancellationError)
                        events.append("cancelled \(app)")
                    }
                }
            )
            precondition(events == ["off", "installed 1", "success 1", "cancelled 2", "cancelled 3", "on"])
        }.value

        print("Cellular batch refresh tests passed")
    }
}
