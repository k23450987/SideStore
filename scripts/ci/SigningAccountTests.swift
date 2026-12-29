import Foundation

@main
struct SigningAccountTests {
    static func expect<T>(_ expected: SigningAccountError, _ body: () throws -> T) {
        do {
            _ = try body()
            fatalError("Expected \(expected)")
        } catch {
            precondition(error as? SigningAccountError == expected, "Unexpected error: \(error)")
        }
    }

    static func main() async throws {
        let ids = (0...5).map { SigningAccountID(accountID: "user\($0)", teamID: "TEAM\($0)") }
        var directory = SigningDirectory(primary: ids[0])
        try directory.validate()
        expect(.duplicate) { try directory.adding(ids[0], reconnecting: nil) }
        expect(.wrongAccount) { try directory.adding(ids[0], reconnecting: ids[0]) }
        for id in ids[1...4] {
            precondition(directory.canAdd)
            directory = try directory.adding(id, reconnecting: nil)
        }
        precondition(!directory.canAdd && directory.accounts.count == 5)
        expect(.limit) { try directory.adding(ids[5], reconnecting: nil) }
        expect(.duplicate) { try directory.adding(ids[3], reconnecting: nil) }
        expect(.duplicate) {
            try directory.adding(SigningAccountID(accountID: ids[1].accountID, teamID: ids[5].teamID), reconnecting: nil)
        }
        expect(.duplicate) {
            try directory.adding(SigningAccountID(accountID: ids[5].accountID, teamID: ids[1].teamID), reconnecting: nil)
        }
        expect(.wrongAccount) { try directory.adding(ids[2], reconnecting: ids[3]) }
        expect(.wrongAccount) { try directory.removing(ids[0], hasInstalledApps: false) }
        expect(.inUse) { try directory.removing(ids[3], hasInstalledApps: true) }
        let reconnected = try directory.adding(ids[2], reconnecting: ids[2])
        precondition(reconnected == directory)
        let bytes = try JSONEncoder().encode(directory)
        let restored = try JSONDecoder().decode(SigningDirectory.self, from: bytes)
        try restored.validate()
        precondition(restored == directory)
        try exerciseAppIDs(restored)
        let corrupt = SigningDirectory(primary: ids[0], additional: [ids[0]])
        expect(.invalidDirectory) { try corrupt.validate() }

        // The app itself stays on the primary, including older versions with a nil Team.
        let host = try restored.owner(isSideStore: true, teamID: ids[2].teamID, accountID: nil,
                                      legacyProfileTeam: nil, resignedID: "host.TEAM2")
        precondition(host == ids[0])
        for id in directory.accounts {
            let bound = try restored.owner(isSideStore: false, teamID: id.teamID, accountID: id.accountID,
                                           legacyProfileTeam: nil, resignedID: "custom.app")
            let byProfile = try restored.owner(isSideStore: false, teamID: nil, accountID: nil,
                                               legacyProfileTeam: id.teamID, resignedID: "custom.app")
            let bySuffix = try restored.owner(isSideStore: false, teamID: nil, accountID: nil,
                                              legacyProfileTeam: nil, resignedID: "old.app." + id.teamID)
            precondition([bound, byProfile, bySuffix].allSatisfy { $0 == id })
        }
        expect(.missingOwner) {
            try restored.owner(isSideStore: false, teamID: "TEAM2", accountID: ids[1].accountID,
                               legacyProfileTeam: nil, resignedID: "app.TEAM2")
        }
        expect(.missingOwner) {
            try restored.owner(isSideStore: false, teamID: nil, accountID: nil,
                               legacyProfileTeam: nil, resignedID: "ambiguous.TEAM1.app")
        }
        let smaller = try restored.removing(ids[2], hasInstalledApps: false)
        expect(.missingOwner) {
            try smaller.owner(isSideStore: false, teamID: ids[2].teamID, accountID: nil,
                              legacyProfileTeam: ids[0].teamID, resignedID: "app.TEAM0")
        }
        let replacement = try smaller.adding(ids[5], reconnecting: nil)
        precondition(!replacement.canAdd && !replacement.accounts.contains(ids[2]))

        let requirement = SigningProfileRequirement(teamID: "TEAM1", bundleID: "app.widget", certificateSerial: "0ABC")
        try requirement.validate(profileTeam: "TEAM1", profileBundle: "app.widget", profileSerials: ["0abc"])
        expect(.wrongProfile) {
            try requirement.validate(profileTeam: "TEAM2", profileBundle: "app.widget", profileSerials: ["0ABC"])
        }
        expect(.wrongProfile) {
            try requirement.validate(profileTeam: "TEAM1", profileBundle: "app", profileSerials: ["0ABC"])
        }
        expect(.wrongProfile) {
            try requirement.validate(profileTeam: "TEAM1", profileBundle: "app.widget", profileSerials: ["BAD"])
        }

        let gate = SigningOperationGate()
        try gate.beginPipeline(exclusive: false)
        try gate.beginPipeline(exclusive: false)
        expect(.busy) { try gate.beginEditing() }
        expect(.busy) { try gate.beginPipeline(exclusive: true) }
        gate.endPipeline()
        gate.endPipeline()
        try gate.beginPipeline(exclusive: true)
        expect(.busy) { try gate.beginPipeline(exclusive: false) }
        expect(.busy) { try gate.beginPipeline(exclusive: true) }
        gate.endPipeline()
        try gate.beginEditing()
        expect(.busy) { try gate.beginEditing() }
        expect(.busy) { try gate.beginPipeline(exclusive: true) }
        gate.endEditing()

        // One app each from two accounts must still be a single cellular batch.
        await exerciseBatch([ids[1], ids[0]], failed: nil)
        let mixed = Array(directory.accounts.reversed()) + directory.accounts
        for id in directory.accounts {
            await exerciseBatch(mixed, failed: id)
        }
        try await exerciseSessions(directory.accounts)
        try await exerciseDeviceAccess(directory.accounts)
        print("Signing accounts passed: 5-account cap, reconnect, ownership, legacy data, profile checks, mixed cellular batches and isolated sessions")
    }

    static func exerciseAppIDs(_ directory: SigningDirectory) throws {
        let owners = try directory.appIDOwners(selected: nil)
        precondition(owners.count == 5 && owners == directory.accounts)
        let entry = SigningAppIDList.Entry(identifier: "same-id", name: "Example",
                                          bundleIdentifier: "example.app", expirationDate: nil)
        let second = SigningAppIDList.Entry(identifier: "other-id", name: "Another",
                                           bundleIdentifier: "another.app", expirationDate: nil)
        var primary = SigningAppIDList(owner: owners[0], free: true, connected: true)
        try primary.update([entry], for: owners[0], cached: true)
        primary.markUnavailable()
        precondition(primary.entries.count == 1 && primary.remaining == nil && primary.status == .unavailable)
        for id in owners.dropFirst() {
            let selected = try directory.appIDOwners(selected: id)
            precondition(selected == [id])
            var list = SigningAppIDList(owner: id, free: true, connected: true)
            try list.update([entry, second, entry], for: id)
            precondition(list.entries.map(\.identifier) == ["other-id", "same-id"] && list.remaining == 8)
            expect(.wrongAccount) { try list.update([], for: owners[0]) }
            precondition(list.remaining == 8 && primary.entries.count == 1)
            try list.update([], for: id)
            precondition(list.remaining == 10)
        }
        let removed = try directory.removing(owners[1], hasInstalledApps: false)
        expect(.wrongAccount) { try removed.appIDOwners(selected: owners[1]) }
        var disconnected = SigningAppIDList(owner: owners[2], free: true, connected: false)
        expect(.reconnect) { try disconnected.update([entry], for: owners[2]) }
        precondition(disconnected.status == .signedOut && disconnected.remaining == nil)
        var paid = SigningAppIDList(owner: owners[0], free: false, connected: true)
        try paid.update([entry], for: owners[0])
        precondition(paid.status == .ready && paid.remaining == nil)
        print("App IDs passed: five owners, account filter, isolated quotas, offline and signed-out states")
    }

    static func exerciseBatch(_ ordered: [SigningAccountID], failed: SigningAccountID?) async {
        var cache = SigningResourceCache<String>()
        var reads = [SigningAccountID: Int]()
        var prepared: [String] = []
        for id in ordered {
            do {
                let value = try cache.value(for: id) {
                    reads[id, default: 0] += 1
                    if id == failed { throw SigningAccountError.reconnect }
                    return id.teamID
                }
                precondition(value == id.teamID)
                prepared.append(value)
            } catch {
                precondition(id == failed)
            }
        }
        precondition(reads.values.allSatisfy { $0 == 1 })
        var events = [String]()
        await refreshCellularBatch(prepared, turnOffData: { events.append("off") }, turnOnData: { events.append("on") },
            refresh: { $0 }, completed: { team, result in
                precondition((try? result.get()) == team)
                events.append(team)
            })
        precondition(events == ["off"] + ordered.filter { $0 != failed }.map(\.teamID) + ["on"])
    }

    static func exerciseSessions(_ ids: [SigningAccountID]) async throws {
        try await withThrowingTaskGroup(of: (String, String).self) { group in
            for _ in 0..<40 {
                for id in ids {
                    group.addTask {
                        let team = try await TaskChainCoalescer.shared.coalesce(key: id.sessionKey) {
                            await Task.yield()
                            return id.teamID
                        }
                        return (team, id.teamID)
                    }
                }
            }
            for try await (actual, expected) in group { precondition(actual == expected) }
        }
    }

    private actor DeviceProbe {
        var owner: SigningAccountID?
        var calls = 0

        func request(_ id: SigningAccountID, fail: Bool) async throws -> SigningAccountID {
            precondition(owner == nil, "Two requests entered the device cache")
            owner = id
            calls += 1
            defer { owner = nil }
            await Task.yield()
            precondition(owner == id)
            if fail { throw SigningAccountError.reconnect }
            return id
        }
    }

    static func exerciseDeviceAccess(_ ids: [SigningAccountID]) async throws {
        let device = TaskMutexSerializer()
        let probe = DeviceProbe()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for round in 0..<20 {
                for id in ids {
                    group.addTask {
                        do {
                            let result = try await device.withLock {
                                try await probe.request(id, fail: round == 0)
                            }
                            precondition(result == id && round != 0)
                        } catch SigningAccountError.reconnect {
                            precondition(round == 0)
                        }
                    }
                }
            }
            try await group.waitForAll()
        }
        let cancelled = Task {
            try await device.withLock {
                while !Task.isCancelled { await Task.yield() }
                try Task.checkCancellation()
            }
        }
        cancelled.cancel()
        do { try await cancelled.value; fatalError("Expected cancellation") }
        catch is CancellationError {}
        let calls = await device.withLock { await probe.calls }
        precondition(calls == 20 * ids.count)
        print("Device cache passed: 100 serialized reads, failure isolation and cancellation")
    }
}
