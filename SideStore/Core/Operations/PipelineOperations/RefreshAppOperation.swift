//
//  RefreshAppOperation.swift
//  AltStore
//
//  Created by Riley Testut on 2/27/20.
//  Copyright © 2020 Riley Testut. All rights reserved.
//

import Foundation
import CoreData
import SideSign

final class RefreshAppOperation: BasePipelineOperation<InstallAppOperationContext, InstalledApp>, @unchecked Sendable {
    
    override func execute(parentProgress: Progress?) async throws -> InstalledApp {
        let startTime = CFAbsoluteTimeGetCurrent()
        debugLog("[RefreshAppOperation] execute() started")
        defer {
            let elapsed = CFAbsoluteTimeGetCurrent() - startTime
            debugLog("[RefreshAppOperation] execute() took: \(String(format: "%.3fs", elapsed))")
        }
        try await super.executePreconditionCheck(parentProgress: parentProgress)
        
        guard self.context.targetAppBundle != nil, let app = self.context.installedApp else {
            throw OperationError.invalidParameters("Missing installed app for '\(self.context.bundleIdentifier)'.")
        }
        let mainID = self.context.targetBundleIdentifier
        guard let profiles = self.context.provisioningProfiles,
              let refreshProfiles = RefreshProfiles(profiles, mainBundleID: mainID, useMainProfile: self.context.useMainProfile) else {
            throw OperationError.invalidParameters("Missing main profile for '\(mainID)'.")
        }
        self.setProgress(10)

        let batch = PendingProfileBatch(bundleID: self.context.bundleIdentifier,
                                        appID: app.objectID,
                                        profiles: refreshProfiles,
                                        certStatus: self.context.targetCertStatus,
                                        progress: self.progress)
        if self.context.isCellularRefreshGroup {
            self.context.sharedContext.addPendingProfileBatch(batch)
            self.setProgress(85)
            return app
        }

        await CellularRefreshManager.shared.turnOffDataIfNeeded()
        do {
            try await batch.installProfiles()
        } catch {
            await CellularRefreshManager.shared.turnOnDataIfNeeded()
            throw error
        }
        await CellularRefreshManager.shared.turnOnDataIfNeeded()

        self.setProgress(80)
        let dbContext = self.context.dbBackgroundContext
        let installedApp = try await dbContext.perform {
            try batch.updateInstalledApp(in: dbContext)
        }
        self.setProgress(100)
        return installedApp
    }
}

/// Keep the Core Data object ID across queues, and retain the profiles until installation succeeds.
struct PendingProfileBatch {
    let bundleID: String
    let appID: NSManagedObjectID
    let profiles: RefreshProfiles<ALTProvisioningProfile>
    let certStatus: CertificateStatus?
    let progress: Progress

    func installProfiles() async throws {
        try await profiles.install { profile in
            try Task.checkCancellation()
            guard !progress.isCancelled else { throw CancellationError() }
            try await installProvisioningProfiles(profile.data)
        }
    }

    func updateInstalledApp(in dbContext: NSManagedObjectContext) throws -> InstalledApp {
        guard let app = try dbContext.existingObject(with: appID) as? InstalledApp, !app.isDeleted else {
            throw OperationError.invalidParameters("Could not find installed database record for '\(bundleID)'.")
        }
        app.update(provisioningProfile: profiles.main)
        if let certStatus {
            app.certificateStatus = certStatus
        }
        for appExtension in app.appExtensions {
            if let profile = profiles.profile(forExtension: appExtension.bundleIdentifier,
                                              customID: appExtension.customBundleIdentifier) {
                appExtension.update(provisioningProfile: profile)
            }
        }
        return app
    }
}
