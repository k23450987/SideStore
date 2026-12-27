//
//  InjectBatchProfilesOperation.swift
//  SideStore
//
//  Created by Magesh K on 14/09/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation
import CoreData
import SideSign

final class InjectBatchProfilesOperation: BaseStandaloneOperation<StandaloneOperationContext, [String: Result<InstalledApp, Error>]>, @unchecked Sendable {
    let batches: [PendingProfileBatch]

    init(batches: [PendingProfileBatch], context: StandaloneOperationContext) throws {
        self.batches = batches
        try super.init(context: context)
    }

    override func execute(parentProgress: Progress?) async throws -> [String: Result<InstalledApp, Error>] {
        try await super.executePreconditionCheck(parentProgress: parentProgress)
        debugLog("[InjectBatchProfilesOperation] Running batch injection for \(batches.count) app(s)")

        let manager = CellularRefreshManager.shared
        let dbContext = self.context.dbBackgroundContext
        var results = [String: Result<InstalledApp, Error>]()
        await refreshCellularBatch(
            batches,
            turnOffData: { _ = await manager.turnOffDataIfNeeded() },
            turnOnData: { _ = await manager.turnOnDataIfNeeded() },
            refresh: { batch in
                guard !self.isCancelled else { throw CancellationError() }
                try await batch.installProfiles()
                return try await dbContext.perform {
                    do {
                        let app = try batch.updateInstalledApp(in: dbContext)
                        if dbContext.hasChanges { try dbContext.save() }
                        return app
                    } catch {
                        // This context is dedicated to the batch. Never save a failed
                        // app's dates along with the next successful app.
                        dbContext.rollback()
                        throw error
                    }
                }
            },
            completed: { batch, result in
                results[batch.bundleID] = result
                batch.progress.completedUnitCount = 100
            }
        )
        self.setProgress(100)
        return results
    }
}
