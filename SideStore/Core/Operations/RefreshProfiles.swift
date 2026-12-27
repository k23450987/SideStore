/// FetchProvisioningProfilesOperation keys the main profile by the effective bundle ID.
/// An extension can have a different expiration date, even when it arrives first.
struct RefreshProfiles<Profile> {
    let main: Profile
    private let extensions: [String: Profile]
    private let useMainProfile: Bool

    init?(_ profiles: [String: Profile], mainBundleID: String, useMainProfile: Bool) {
        var remaining = profiles
        guard let main = remaining.removeValue(forKey: mainBundleID) else { return nil }
        self.main = main
        self.extensions = remaining
        self.useMainProfile = useMainProfile
    }

    func profile(forExtension bundleID: String, customID: String?) -> Profile? {
        if useMainProfile { return main }
        if let customID, let profile = extensions[customID] { return profile }
        return extensions[bundleID]
    }

    func install(using installProfile: (Profile) async throws -> Void) async throws {
        try await installProfile(main)
        for profile in extensions.values {
            try await installProfile(profile)
        }
    }
}

/// One data toggle for the entire group. A failed app must not interrupt the
/// remaining apps or skip restoring cellular data. Preserve completed results on cancellation.
func refreshCellularBatch<Batch, App>(
    _ batches: [Batch],
    turnOffData: () async -> Void,
    turnOnData: () async -> Void,
    refresh: (Batch) async throws -> App,
    completed: (Batch, Result<App, Error>) -> Void
) async {
    guard !batches.isEmpty else { return }
    if !Task.isCancelled { await turnOffData() }
    for batch in batches {
        do {
            try Task.checkCancellation()
            let app = try await refresh(batch)
            completed(batch, .success(app))
        } catch {
            completed(batch, .failure(error))
        }
    }
    await turnOnData()
}
