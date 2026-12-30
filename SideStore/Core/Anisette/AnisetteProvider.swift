//
//  AnisetteProvider.swift
//  SideStore
//
//  Created by Magesh K on 8/9/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation
import SideSign

enum AnisetteProvider {
    // Independent team sessions can reach SideSign at the same time. Its
    // device cache and provisioning data must have only one writer at a time.
    private static let deviceAccess = TaskMutexSerializer()

    /// A login and its provisioning requests share a private cache. Failed
    /// attempts never leave an unverified response in the refresh cache.
    struct SignIn: Sendable {
        fileprivate let update: AnisetteUpdate
        fileprivate let provider = SideSign.AnisetteDataManager()

        func fetch(handler: AnisetteServerHandler? = nil) async throws -> ALTAnisetteData {
            try await deviceAccess.withLock {
                try await retrieve(update: update, provider: provider, handler: handler)
            }
        }

        func commit() async {
            await deviceAccess.withLock {
                if persist(update) {
                    SideSign.AnisetteDataManager.shared.clearCache()
                }
            }
        }
    }

    static func beginSignIn() async -> SignIn {
        await deviceAccess.withLock { SignIn(update: AnisetteUpdate(currentState())) }
    }

    static func fetch() async throws -> ALTAnisetteData {
        try await deviceAccess.withLock {
            let update = AnisetteUpdate(currentState())
            let data = try await retrieve(update: update, provider: .shared, handler: nil)
            persist(update)
            return data
        }
    }

    static func clearCache() async {
        await deviceAccess.withLock {
            SideSign.AnisetteDataManager.shared.clearCache()
        }
    }

    private static func currentState() -> AnisetteState {
        let config = AnisetteConfigManager.shared
        let settings = UserDefaults.standard
        return AnisetteState(identifier: config.anisetteIdentifier, provisioning: config.anisetteAdiBlob,
                             server: settings.menuAnisetteURL, acceptedLegacyServer: settings.defaultServerURL,
                             onDevice: settings.useOnDeviceAnisette, rotationDisabled: settings.disableAnisetteRotation,
                             serverList: settings.menuAnisetteList)
    }

    @discardableResult
    private static func persist(_ update: AnisetteUpdate) -> Bool {
        guard let next = update.changes(ifCurrent: currentState()) else { return false }
        let original = update.original
        let config = AnisetteConfigManager.shared
        if next.identifier != original.identifier { config.anisetteIdentifier = next.identifier }
        if next.provisioning != original.provisioning { config.anisetteAdiBlob = next.provisioning }
        if next.server != original.server { UserDefaults.standard.menuAnisetteURL = next.server }
        if next.acceptedLegacyServer != original.acceptedLegacyServer {
            UserDefaults.standard.defaultServerURL = next.acceptedLegacyServer
        }
        return true
    }

    private static func retrieve(update: AnisetteUpdate, provider: SideSign.AnisetteDataManager,
                                 handler: AnisetteServerHandler?) async throws -> ALTAnisetteData {
        try Task.checkCancellation()
        let state = update.state
        if state.onDevice {
            debugLog("[AnisetteProvider] Fetching anisette via On-Device Anisette (ODA)...")
            return try await OnDeviceAnisetteManager.shared.fetchAnisetteData(update: update)
        }
        debugLog("[AnisetteProvider] Fetching anisette via remote server...")
        let serverUrlStrings = await AnisetteServersManager.shared.getActiveServerURLs()
        let servers = serverUrlStrings.compactMap { URL(string: $0) }
        guard !servers.isEmpty else {
            throw AnisetteError.noServersConfigured
        }

        let lastServer = state.server
        let startIndex = servers.firstIndex(where: { $0.absoluteString == lastServer }) ?? 0

        let existingBlob = state.provisioning.flatMap { Data(base64Encoded: $0) }
        let headers = await AnisetteConfigManager.shared.makeRequestHeaders()

        let (anisetteData, newAdiBlob) = try await provider.fetchAnisetteDataWithFailover(
            servers: state.rotationDisabled ? [servers[startIndex]] : servers,
            startIndex: state.rotationDisabled ? 0 : startIndex,
            identifier: update.deviceID,
            existingAdiBlob: existingBlob,
            headers: headers,
            onError: { error in
                if let anisetteError = error as? SideSign.AnisetteError,
                   case .outdatedV1Server(let serverURL, _) = anisetteError {
                    if update.state.acceptedLegacyServer == serverURL.absoluteString {
                        return true
                    }
                    if let handler = handler {
                        let shouldContinue = try await handler.warnOutdatedAnisetteServer()
                        if shouldContinue {
                            update.acceptLegacyServer(serverURL)
                        }
                        return shouldContinue
                    }
                }
                return false
            },
            onSuccess: { successfulServer in
                update.select(successfulServer)
                debugLog("[AnisetteProvider] Successfully fetched Anisette data from \(successfulServer.absoluteString)")
            }
        )

        update.provision(newAdiBlob)
        return anisetteData
    }
}
