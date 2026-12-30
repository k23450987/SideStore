//
//  CertificateProvisioningFlow.swift
//  SideStore
//
//  Created by Magesh K on 13/09/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

@preconcurrency import UIKit
import Foundation
import SideSign

protocol CertificateProvisioningHandler: AnyObject, Sendable {
    func resolveRevocation(certificates: [ALTX509Certificate], teamType: ALTTeamType, additionalTeamID: String?) async throws -> RevokeDecision
    func resolveProvisioningError(_ error: Error) async -> ProvisioningErrorDecision
}

final class CertificateProvisioningFlow: @unchecked Sendable {
    weak var handler: CertificateProvisioningHandler?
    let skipCertificateProvisioning: Bool
    private(set) var portalCertificates: [ALTX509Certificate]?
    private(set) var pendingCertificate: ActiveSigningCertificate?
    
    init(handler: CertificateProvisioningHandler? = nil, skipCertificateProvisioning: Bool = false) {
        self.handler = handler
        self.skipCertificateProvisioning = skipCertificateProvisioning
    }
    
    func resolveCertificate(for team: ALTTeam, portal: DeveloperPortalProxy = .shared) async throws -> ALTCertificate? {
        while true {
            do {
                return try await self.performCertificateResolution(for: team, portal: portal)
            } catch {
                if let handler = self.handler {
                    let decision = await handler.resolveProvisioningError(error)
                    switch decision {
                    case .retry:
                        continue
                    case .skip:
                        return nil
                    case .cancel:
                        throw OperationError.cancelled
                    }
                } else {
                    throw error
                }
            }
        }
    }
    
    private func performCertificateResolution(for team: ALTTeam, portal: DeveloperPortalProxy) async throws -> ALTCertificate? {
        let activeCert = CertificateManager.shared.activeCertificate?.certificate
        let isCustomCert = activeCert?.data.map { data in
            let details = parseCertificate(derData: data)
            return !details.subject.contains(team.identifier) && !details.issuer.contains(team.identifier)
        } ?? false
        
        if isCustomCert {
            debugLog("[CertificateProvisioningFlow] Custom active certificate detected (Subject OU mismatch with Team ID '\(team.identifier)'). Bypassing portal fetch.")
            return activeCert
        } else if self.skipCertificateProvisioning {
            return activeCert
        } else {
            let certificate = try await self.fetchCertificate(for: team, portal: portal)
            if portal === DeveloperPortalProxy.shared {
                try CertificateManager.shared.setActiveCertificate(certificate)
            } else {
                // A cancelled primary reconnect must not replace the active certificate.
                pendingCertificate = try CertificateManager.shared.prepareActiveCertificate(certificate)
            }
            return certificate
        }
    }
    
    func fetchPortalCertificates(for team: ALTTeam) async throws -> [ALTX509Certificate] {
        if let cached = self.portalCertificates {
            return cached
        }
        let fetched = try await DeveloperPortalProxy.shared.fetchCertificates(team: team)
        self.portalCertificates = fetched
        return fetched
    }
    
    private func fetchCertificate(for team: ALTTeam, portal: DeveloperPortalProxy) async throws -> ALTCertificate {
        let portalCertificates = try await portal.fetchCertificates(team: team)
        self.portalCertificates = portalCertificates
        
        let mainBundleCertSerial = Bundle.main.object(forInfoDictionaryKey: Bundle.Info.certificateID) as? String
        
        if let activeCert = CertificateManager.shared.activeCertificate,
           let certificate = portalCertificates.first(where: { $0.serialNumber == activeCert.serialNumber }) 
        {
            var keyStoreCert = activeCert.certificate
            keyStoreCert.machineIdentifier = certificate.machineIdentifier

            if let mainBundleCertSerial = mainBundleCertSerial, 
                mainBundleCertSerial.lowercased() != activeCert.serialNumber.lowercased() 
            {
                debugLog("[CertificateProvisioningFlow] Active certificate (\(activeCert.serialNumber)) and running bundle certificate (\(mainBundleCertSerial)) mismatch detected. Running Bundle Certificate is still active on the Paid account portal. Using active Keychain certificate.")
            }
            return keyStoreCert
        }
        
        if let mainBundleCertSerial = mainBundleCertSerial,
           let certificate = portalCertificates.first(where: { $0.serialNumber.lowercased() == mainBundleCertSerial.lowercased() }),
           var cert = CertificateManager.shared.getSignableCertificate(for: mainBundleCertSerial, fallbackPassword: certificate.machineIdentifier) 
        {
            cert.machineIdentifier = certificate.machineIdentifier
            debugLog("[CertificateProvisioningFlow] Using running bundle certificate (\(cert.serialNumber)) with valid private key from signable cache.")
            return cert
        }
        
        if portalCertificates.isEmpty {
            return try await self.requestCertificate(for: team, portal: portal)
        } else {
            return try await self.replaceCertificate(portalCertificates: portalCertificates, for: team, portal: portal)
        }
    }
    
    // A secondary login never installs a global active certificate, consults the
    // running SideStore binary, or accepts an unrelated custom certificate.
    func additionalCertificate(for team: ALTTeam, portal: DeveloperPortalProxy,
                               previous: ALTCertificate?) async throws -> ALTCertificate {
        let available = try await portal.fetchCertificates(team: team)
        if let previous, let match = available.first(where: { $0.serialNumber == previous.serialNumber }) {
            return ALTCertificate(x509: match, privateKey: previous.privateKey)
        }
        // Paid teams can also list distribution and Mac certificates. Those
        // keys cannot be used for an iOS development profile.
        for certificate in available {
            if team.type != .free {
                let rawType = certificate.certificateType?.replacingOccurrences(of: "_", with: "-")
                let type = rawType.flatMap { CertificateType(argument: $0) }
                    ?? CertificateType(argument: String(certificate.name.prefix { $0 != ":" }))
                guard certificate.expiryDate > Date(), type == .development || type == .iosDevelopment else {
                    continue
                }
            }
            if let imported = CertificateManager.shared.getLocalCertificate(serialNumber: certificate.serialNumber),
               imported.serialNumber == certificate.serialNumber {
                return ALTCertificate(x509: certificate, privateKey: imported.privateKey)
            }
        }
        // A paid team may have other developers' certificates. Request a new
        // development certificate without offering to revoke the team's keys.
        if team.type == .individual || team.type == .organization {
            return try await requestCertificate(for: team, portal: portal)
        }
        return try await replaceCertificate(portalCertificates: available, for: team, portal: portal)
    }

    private func requestCertificate(for team: ALTTeam, portal: DeveloperPortalProxy = .shared) async throws -> ALTCertificate {
        let deviceName = await UIDevice.current.name
        let accountName = team.account?.firstName ?? team.name
        let machineName = "SideStore - \(accountName)'s \(deviceName)"
        debugLog("[CertificateProvisioningFlow] Requesting certificate for machineName '\(machineName)'...")

        do {
            let newPortalCertificate = try await portal.createCertificate(machineName: machineName, team: team)
            debugLog("[CertificateProvisioningFlow] Successfully requested new portal certificate (Serial: \(newPortalCertificate.serialNumber)).")
            
            // Do not lose a newly issued private key if a secondary account's
            // follow-up list request fails after Apple accepts the CSR.
            if portal.isAdditionalAccount { return newPortalCertificate }
            let portalCertificates = try await portal.fetchCertificates(team: team)
            self.portalCertificates = portalCertificates

            let finalCert: ALTCertificate
            if let fullX509 = portalCertificates.first(where: { $0.serialNumber.lowercased() == newPortalCertificate.serialNumber.lowercased() }) {
                finalCert = ALTCertificate(x509: fullX509, privateKey: newPortalCertificate.privateKey)
            } else {
                finalCert = newPortalCertificate
            }

            return finalCert
        } catch {
            debugLog("[CertificateProvisioningFlow] requestCertificate: Failed with error: \(error)")
            throw error
        }
    }
    
    private func replaceCertificate(portalCertificates: [ALTX509Certificate], for team: ALTTeam, portal: DeveloperPortalProxy = .shared) async throws -> ALTCertificate {
        let iosCertificates = portalCertificates.filter { cert in
            let nameLower = cert.name.lowercased()
            return nameLower.contains("ios development") || nameLower.contains("iphone developer")
        }

        debugLog("[CertificateProvisioningFlow] replaceCertificate: Starting. Total certs on portal: \(portalCertificates.count), iOS Development certs: \(iosCertificates.count)")
        
        if iosCertificates.isEmpty {
            debugLog("[CertificateProvisioningFlow] replaceCertificate: No iOS Development certificates found on portal. Requesting new...")
            return try await self.requestCertificate(for: team, portal: portal)
        }
        
        if let handler = self.handler {
            debugLog("[CertificateProvisioningFlow] replaceCertificate: Presenting revoke alert for \(iosCertificates.count) iOS Development cert(s)...")
            let action = try await handler.resolveRevocation(certificates: iosCertificates, teamType: team.type,
                additionalTeamID: portal.isAdditionalAccount ? team.identifier : nil)
            debugLog("[CertificateProvisioningFlow] replaceCertificate: User action was \(action)")
            switch action {
            case .keepExisting:
                debugLog("[CertificateProvisioningFlow] replaceCertificate: Keeping existing, calling requestCertificate...")
                return try await self.requestCertificate(for: team, portal: portal)
                
            case .revokeSelected(let certsToRevoke):
                debugLog("[CertificateProvisioningFlow] replaceCertificate: Revoking \(certsToRevoke.count) selected certificate(s)...")
                var firstError: Error? = nil

                for certificate in certsToRevoke {
                    do {
                        debugLog("[CertificateProvisioningFlow] replaceCertificate: Revoking certificate '\(certificate.machineName ?? certificate.name)' (Serial: \(certificate.serialNumber))...")
                        _ = try await portal.revokeCertificate(certificate, team: team)
                        debugLog("[CertificateProvisioningFlow] replaceCertificate: Revoke succeeded.")
                    } catch {
                        debugLog("[CertificateProvisioningFlow] replaceCertificate: Revoke failed with error: \(error)")
                        if firstError == nil {
                            firstError = error
                        }
                    }
                }

                if let error = firstError {
                    debugLog("[CertificateProvisioningFlow] replaceCertificate: Error occurred during revocation, throwing...")
                    throw error
                } else {
                    debugLog("[CertificateProvisioningFlow] replaceCertificate: Selected certificates successfully revoked. Requesting new certificate...")
                    return try await self.requestCertificate(for: team, portal: portal)
                }
            }
        } else {
            return try await self.requestCertificate(for: team, portal: portal)
        }
    }
}
