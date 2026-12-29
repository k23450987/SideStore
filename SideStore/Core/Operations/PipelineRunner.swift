//
//  PipelineRunner.swift
//  AltStore
//
//  Created by Magesh K on 8/3/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

@preconcurrency import UIKit
import CoreData
import SideSign


protocol PipelineProgress: Sendable{
    func progress(for operation: AppOperation) -> Progress?
    func set(_ progress: Progress?, for operation: AppOperation)
}
protocol PipelineExecutionContext: AnyObject, Sendable {
    var isActivelyManagingAnyApp: Bool { get }
}
protocol PipelineErrorLogger: AnyObject, Sendable {
    func log(_ error: Error, operation: LoggedError.Operation, app: AppProtocol)
    func getMappedError(for operation: AppOperation, error: Error) -> Error
}


// Pipeline based App Operations
final class PipelineRunner: Sendable
{
    let progress: PipelineProgress
    let context: PipelineExecutionContext
    let logger: PipelineErrorLogger
    let defaultEntitlements: [ALTEntitlement: any Sendable]
    
    init(progress: PipelineProgress,
         context: PipelineExecutionContext,
         logger: PipelineErrorLogger,
         defaultEntitlements: [ALTEntitlement: any Sendable] = [:])
    {
        self.progress = progress
        self.context = context
        self.logger = logger
        self.defaultEntitlements = defaultEntitlements
    }
    
    @discardableResult
    func performSingleOperation(_ operation: AppOperation,
                                handler: PipelineExecutionHandler,
                                dbContext: NSManagedObjectContext,
                                updating appID: NSManagedObjectID? = nil,
                                completionHandler: @escaping (Result<InstalledApp, Error>) -> Void) -> RefreshGroup
    {
        let group = RefreshGroup(dbContext: dbContext)
        group.completionHandler = { (results) in
            do
            {
                guard let result = results.values.first else {
                    throw group.error ?? OperationError.unknownResult
                }
                let installedApp = try result.get()
                completionHandler(.success(installedApp))
            }
            catch
            {
                completionHandler(.failure(error))
            }
        }
        debugLog("[AppManager] performSingleOperation started for: \(operation.bundleIdentifier)")
        group.activeTask = Task.detached {
            do {
                debugLog("[AppManager] performSingleOperation executing task for: \(operation.bundleIdentifier)")
                try await self.perform([operation], handler: handler, group: group, updating: appID)
            } catch {
                if Task.isCancelled || error is CancellationError {
                    debugLog("[AppManager] performSingleOperation task CANCELLED for: \(operation.bundleIdentifier)")
                    completionHandler(.failure(OperationError.cancelled))
                    return
                }
                debugLog("[AppManager] performSingleOperation task failed for: \(operation.bundleIdentifier) with error: \(error)")
                completionHandler(.failure(error))
            }
        }
        
        return group
    }
    
    func performVoidOperation(_ operation: AppOperation,
                              handler: PipelineExecutionHandler,
                              dbContext: NSManagedObjectContext,
                              completionHandler: @escaping (Result<Void, Error>) -> Void)
    {
        self.performSingleOperation(operation, handler: handler, dbContext: dbContext) { (result) in
            switch result {
            case .success:
                completionHandler(.success(()))
            case .failure(let error):
                completionHandler(.failure(error))
            }
        }
    }
    
    @discardableResult
    func perform(_ operations: [AppOperation],
                 handler: PipelineExecutionHandler,
                 group: RefreshGroup, updating appID: NSManagedObjectID? = nil) async throws -> RefreshGroup
    {
        try await runOperations(operations, handler: handler, group: group, updating: appID)
        // Completion can start the next operation (e.g. deactivate then activate).
        // Clear progress and release the account gate before making that call.
        await MainActor.run {
            group.completionHandler?(group.results)
        }
        return group
    }

    private func runOperations(_ operations: [AppOperation], handler: PipelineExecutionHandler,
                               group: RefreshGroup, updating appID: NSManagedObjectID?) async throws {
        try SigningOperationGate.shared.beginPipeline(exclusive: SigningAccounts.configured)
        defer { SigningOperationGate.shared.endPipeline() }

        let operations = operations.filter { progress.progress(for: $0) == nil || progress.progress(for: $0)?.isCancelled == true }
        guard !operations.isEmpty else { throw OperationError.cancelled }
        
        let backgroundTaskID = await MainActor.run {
            var taskID = UIBackgroundTaskIdentifier.invalid
            taskID = UIApplication.shared.beginBackgroundTask(withName: "com.altstore.AppManager.perform") {
                UIApplication.shared.endBackgroundTask(taskID)
            }
            return taskID
        }
        
        // Disable the idleTimeout
        await MainActor.run {
            if !UIApplication.shared.isIdleTimerDisabled {
                UIApplication.shared.isIdleTimerDisabled = UserDefaults.standard.isIdleTimeoutDisableEnabled
            }
        }
        
        defer {
            for operation in operations {                   // Clean up progress for all operations
                progress.set(nil, for: operation)
            }
            if let error = group.error {            // Mark error as-is
                for operation in operations {
                    group.set(.failure(error), forAppWithBundleIdentifier: operation.bundleIdentifier)
                }
            }
            
            
            // Re-enable idleTimeout if no more actions are running and end background task
            Task { @MainActor in
                if UIApplication.shared.isIdleTimerDisabled && !context.isActivelyManagingAnyApp {
                    UIApplication.shared.isIdleTimerDisabled = false
                }
                if backgroundTaskID != .invalid {
                    UIApplication.shared.endBackgroundTask(backgroundTaskID)
                }
            }
        }
        
        /* Minimuxer Readiness Check */
        do {
            if let readiness = group.shortcutReadiness {
                let started = ProcessInfo.processInfo.systemUptime
                defer {
                    let waited = ProcessInfo.processInfo.systemUptime - started
                    debugLog("[RefreshAllAppsIntent] additional device wait=\(String(format: "%.3f", waited))s")
                }
                try await readiness.value
                guard !readiness.isCancelled else { throw OperationError.cancelled }
                try Task.checkCancellation()
            } else {
                try await ensureMinimuxerReady()
            }
        } catch let opError as OperationError {
            group.error = opError
            for operation in operations {
                let elapsed = CFAbsoluteTimeGetCurrent() - group.operationStartTime
                operation.logSummary(status: "FAILED", elapsed: elapsed, error: opError)
            }
            throw opError
        }
        
        group.progress.totalUnitCount = Int64(operations.count * 100)
        group.progress.completedUnitCount = 1
        
        for operation in operations
        {
            let progress = Progress.discreteProgress(totalUnitCount: 100)
            self.progress.set(progress, for: operation)
            group.progress.addChild(progress, withPendingUnitCount: 100)
        }
        
        
        /* Preflight SideStore specific validations */
        let unhandledOperations = operations.filter { operation in
            let isSideStore = (operation.app as? ALTApplication)?.isAltStoreApp == true ||
                               operation.bundleIdentifier.isAltStoreAppID
            
            if isSideStore {
                return handler.preflightChecksHandler.isResignActive == true
            }
            return true
        }
        
        do {
            let preflightContext = StandaloneOperationContext(steps: .preflightChecks, dbBackgroundContext: group.dbContext)
            let validateOp = try PreflightChecksOperation(
                operations: unhandledOperations,
                handler: handler.preflightChecksHandler,
                context: preflightContext
            )
            try await validateOp.execute()
        } catch {
            group.error = error
            for operation in operations {
                let elapsed = CFAbsoluteTimeGetCurrent() - group.operationStartTime
                operation.logSummary(status: "FAILED", elapsed: elapsed, error: error)
            }
            throw error
        }
        
        
        let operationsCount = operations.count
        let isCellularRefreshGroup = (operationsCount >= 2 && CellularRefreshManager.shared.isCellularMode)
        group.isCellularRefreshGroup = isCellularRefreshGroup
        debugLog("[PipelineRunner] Configured pipeline for \(operationsCount) operation(s): isCellularRefreshGroup = \(isCellularRefreshGroup) (isCellularMode = \(CellularRefreshManager.shared.isCellularMode))")

        let signing = try await SigningBatch()
        let duplicateIDs = Set(Dictionary(grouping: operations, by: \.bundleIdentifier).filter { $0.value.count > 1 }.keys)
        // run the operation pipeline
        try await withThrowingTaskGroup(of: Void.self) { taskGroup in
            for operation in operations {
                if duplicateIDs.contains(operation.bundleIdentifier) {
                    recordFailure(SigningAccountError.duplicateApp, operation: operation, group: group)
                    continue
                }
                taskGroup.addTask {
                    try await self.performOperation(for: operation, handler: handler, group: group, operationsCount: operationsCount, signing: signing, updating: appID)
                }
            }
            while let _ = try await taskGroup.next() {}
        }

        if isCellularRefreshGroup {
            try await finishCellularRefreshes(operations, group: group)
        }
    }
    
    private func finishCellularRefreshes(_ operations: [AppOperation], group: RefreshGroup) async throws {
        // Preparation runs concurrently. Restore the order selected by Refresh All,
        // including SideStore last, and leave any preparation failures untouched.
        var pending = group.sharedContext.takePendingProfiles()
        let batches = operations.compactMap { pending.removeValue(forKey: $0.bundleIdentifier) }
        guard !batches.isEmpty else { return }

        let dbContext = DatabaseManager.shared.persistentContainer.newBackgroundContext()
        let context = StandaloneOperationContext(steps: .injectBatchProfiles, dbBackgroundContext: dbContext)
        let injection = try InjectBatchProfilesOperation(batches: batches, context: context)
        let results = try await injection.execute()
        var didRefresh = false
        for operation in operations {
            let bundleID = operation.bundleIdentifier
            guard let result = results[bundleID] else { continue }
            switch result {
            case .success(let app):
                recordSuccess(app, bundleID: bundleID, operation: operation, group: group)
                didRefresh = true
                if bundleID == StoreApp.altstoreAppID {
                    do {
                        try await scheduleExpirationWarning(for: app, in: dbContext)
                    } catch {
                        debugLog("[PipelineRunner] Failed to schedule expiration warning: \(error)")
                    }
                }
            case .failure(let error):
                recordFailure(error, operation: operation, group: group)
            }
        }

        if didRefresh {
            await MainActor.run { DatabaseManager.shared.viewContext.processPendingChanges() }
            await WidgetDataManager.publishCurrentInstalledApps(in: dbContext)
        }
    }

    private func performOperation(for operation: AppOperation, handler: PipelineExecutionHandler, group: RefreshGroup,
                                  operationsCount: Int, signing: SigningBatch, updating appID: NSManagedObjectID?) async throws {
        debugLog("[AppManager] performOperation: Starting execution for app: \(operation.bundleIdentifier)")
        defer {
            // request update view context's in-mem coredata caches (coz we worked so far on bg context)
            Task { @MainActor in
                DatabaseManager.shared.viewContext.processPendingChanges()
            }
        }
        do {
            let assignment = try await signing.resolve(operation, updating: appID, handler: handler, in: group.dbContext)
            let result = try await self.performPipeline(for: operation, handler: handler, group: group,
                                                        operationsCount: operationsCount, signing: assignment)
            // Queued profiles have not yet been installed. The batch owns their
            // results, expiration reminders and widget update.
            if group.isCellularRefreshGroup && group.sharedContext.hasPendingProfiles(for: operation.bundleIdentifier) {
                return
            }
            if operationsCount <= 1 {
                progress.set(nil, for: operation)
                debugLog("[AppManager] performOperation: completed successfully. progress was reset for installedApp: \(result.bundleIdentifier)")
            }
            
            // persist the result
            let bundleID = result.bundleIdentifier
            let dbContext = group.dbContext
            do {
                try await dbContext.perform {
                    let hasChanges = dbContext.hasChanges
                    if hasChanges {
                        try dbContext.save()
                    }
                    debugLog("[AppManager] performOperation: Context changes were saved for installedApp: \(bundleID)")
                }
            } catch {
                debugLog("[AppManager] perform(): Failed to save InstalledApp to database. \(error.localizedDescription)")
            }
            
            recordSuccess(result, bundleID: bundleID, operation: operation, group: group)
            debugLog("[AppManager] performOperation: Reloading widget timelines...")
            await WidgetDataManager.publishCurrentInstalledApps(in: dbContext)
            debugLog("[AppManager] performOperation: Reloading COMPLETE for widget timelines.")
            
            if bundleID == StoreApp.altstoreAppID {
                try await scheduleExpirationWarning(for: result, in: dbContext)
            }
            if !group.isCellularRefreshGroup { await CellularRefreshManager.shared.turnOnDataIfNeeded() }
        } catch {
            if !group.isCellularRefreshGroup { await CellularRefreshManager.shared.turnOnDataIfNeeded() }
            recordFailure(error, operation: operation, group: group)
        }
    }

    private func scheduleExpirationWarning(for app: InstalledApp, in dbContext: NSManagedObjectContext) async throws {
        let context = StandaloneOperationContext(steps: .scheduleExpirationWarningNotification, dbBackgroundContext: dbContext)
        let notification = try ScheduleExpirationWarningNotificationOperation(installedApp: app, context: context)
        try await notification.execute()
    }

    private func recordSuccess(_ result: InstalledApp, bundleID: String, operation: AppOperation, group: RefreshGroup) {
        group.set(.success(result), forAppWithBundleIdentifier: bundleID)
        debugLog("[AppManager] performOperation: Execution SUCCESS for app: \(operation.bundleIdentifier)")

        let elapsed = CFAbsoluteTimeGetCurrent() - group.operationStartTime
        operation.logSummary(status: "SUCCESS", elapsed: elapsed)
    }

    private func recordFailure(_ error: Error, operation: AppOperation, group: RefreshGroup) {
        progress.set(nil, for: operation)

        let elapsed = CFAbsoluteTimeGetCurrent() - group.operationStartTime
        let isCancelled = Task.isCancelled || error is CancellationError
        let status = isCancelled ? "CANCELLED" : "FAILED"
        if isCancelled {
            debugLog("[AppManager] performOperation: Execution CANCELLED for app: \(operation.bundleIdentifier)")
        } else {
            debugLog("[AppManager] performOperation: Execution FAILED for app: \(operation.bundleIdentifier) with error: \(error.localizedDescription)")
        }
        operation.logSummary(status: status, elapsed: elapsed, error: error)

        if isCancelled {
            // Cancellation error is logged and ignored
            group.set(.failure(OperationError.cancelled), forAppWithBundleIdentifier: operation.bundleIdentifier)
            return
        }

        let mappedError = logger.getMappedError(for: operation, error: error)

        logger.log(error, operation: operation.loggedErrorOperation, app: operation.app)

        group.set(.failure(mappedError), forAppWithBundleIdentifier: operation.bundleIdentifier)
    }
    
    private func performPipeline(for operation: AppOperation, handler: PipelineExecutionHandler, group: RefreshGroup,
                                 operationsCount: Int, signing: SigningAssignment) async throws -> InstalledApp
    {
        let pipelineSteps = PipelineStepDefinition.steps(for: operation)
        let context = InstallAppOperationContext(
            pipelineSteps: pipelineSteps,
            bundleIdentifier: operation.bundleIdentifier,
            dbBackgroundContext: group.dbContext,
            sharedContext: group.sharedContext,
            handler: handler,
            additionalEntitlements: defaultEntitlements,
            signing: signing
        )
        context.isCellularRefreshGroup = group.isCellularRefreshGroup
        context.groupOperationsCount = operationsCount
        
        switch operation {
            case .install(_, let customID), .reinstall(_, let customID):
                context.customBundleIdentifier = customID
            case .update(_, let customID):
                context.customBundleIdentifier = customID
                context.isStoreUpdate = true
            case .resign(_, let mode):
                context.alternateIconMode = mode
            default:
                break
        }
        
        if let app = operation.app as? InstalledApp {
            context.installedApp = app
            context.appBundleFingerprint = app.appBundleFingerprint
            context.useMainProfile = app.useMainProfile
            context.customBundleIdentifier = app.customBundleIdentifier
            context.targetAppBundle = ALTApplication(fileURL: app.fileURL)
        }
        
        context.beginInstallationHandler = { (installedApp) in
            group.beginInstallationHandler?(installedApp)
        }
        
        var downloadingApp = operation.app
        if let installedApp = operation.app as? InstalledApp {
            if case .resign = operation { downloadingApp = installedApp }
            else if let storeApp = installedApp.storeApp, !FileManager.default.fileExists(atPath: installedApp.fileURL.path) {
                downloadingApp = storeApp
            }
        }
        
        let permissionReviewMode: PermissionReviewMode
        switch operation {
            case .install, .reinstall: permissionReviewMode = .all
            case .update: permissionReviewMode = .added
            default: permissionReviewMode = .none
        }
        
        let permissionsMode = UserDefaults.standard.permissionCheckingDisabled ? .none : permissionReviewMode
        let operationProgress = progress.progress(for: operation)
        return try await PipelineExecutor.shared.executePipeline(
            steps: pipelineSteps,
            context: context,
            operation: operation,
            group: group,
            downloadingApp: downloadingApp,
            permissionsMode: permissionsMode,
            operationProgress: operationProgress
        )
    }
}

extension RefreshGroup {
    var context: StandaloneOperationContext {
        let ctx = StandaloneOperationContext(steps: [], dbBackgroundContext: dbContext)
        ctx.error = self.error
        return ctx
    }
}


