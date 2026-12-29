//
//  SideSignConfigManager.swift
//  SideStore
//
//  Created by Magesh K on 11/9/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation
import SideSign

extension SideSignHeaders {
    // The pinned SideSign revision supplies identity defaults even for legacy JSON.
    // Only additional account sign-ins use those two fields.
    func withSideStoreIdentity(_ enabled: Bool) -> Self {
        var headers = self
        headers.grandSlam.clientAppName = enabled ? SideSign.Constants.GrandSlam.clientAppName : ""
        headers.grandSlam.clientBundleID = enabled ? SideSign.Constants.GrandSlam.clientBundleID : ""
        return headers
    }
}

public actor SideSignConfigManager {
    public static let shared = SideSignConfigManager()
    
    private nonisolated var configFileURL: URL {
        let libraryDirectory = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first!
        return libraryDirectory.appendingPathComponent("sidesign-config.json")
    }
    
    public func loadConfig() -> SideSignHeaders {
        applyConfigToDeveloperPortal()
    }

    @discardableResult
    public nonisolated func applyConfigToDeveloperPortal() -> SideSignHeaders {
        let saved = (try? Data(contentsOf: configFileURL)).flatMap {
            try? JSONDecoder().decode(SideSignHeaders.self, from: $0)
        }
        let config = (saved ?? SideSignHeaders()).withSideStoreIdentity(false)
        DeveloperPortal.shared.customHeaders = config
        return config
    }
    
    public func saveConfig(_ headers: SideSignHeaders) {
        let config = headers.withSideStoreIdentity(false)
        let encoder = Foundation.JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let data = try? encoder.encode(config) {
            try? data.write(to: configFileURL, options: .atomic)
        }
        DeveloperPortal.shared.customHeaders = config
    }
    
    public func importFromFile(url: URL) throws -> SideSignHeaders {
        let data = try Data(contentsOf: url)
        let config = try Foundation.JSONDecoder().decode(SideSignHeaders.self, from: data).withSideStoreIdentity(false)
        saveConfig(config)
        return config
    }
    
    public func exportConfigData() -> Data? {
        let config = loadConfig()
        let encoder = Foundation.JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try? encoder.encode(config)
    }
    
    @discardableResult
    public nonisolated func resetToDefaults() -> SideSignHeaders {
        deleteConfigFile()
        let defaultConfig = SideSignHeaders().withSideStoreIdentity(false)
        DeveloperPortal.shared.customHeaders = defaultConfig
        return defaultConfig
    }
    
    public nonisolated func deleteConfigFile() {
        try? FileManager.default.removeItem(at: configFileURL)
    }
    
    public nonisolated func hasConfigFile() -> Bool {
        return FileManager.default.fileExists(atPath: configFileURL.path)
    }
}
