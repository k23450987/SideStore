//
//  SignInOperation.swift
//  SideStore
//
//  Created by Magesh K on 7/9/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

@preconcurrency import UIKit
import Foundation
import CoreData
import SideSign

struct SignInResult {
    let team: ALTTeam
    let certificate: ALTCertificate?
    let session: ALTAppleAPISession
}

final class SignInOperation: BaseStandaloneOperation<StandaloneOperationContext, SignInResult>, @unchecked Sendable {
    
    private struct Login {
        let appleID: String
        let password: String
        let account: ALTAccount
        let session: ALTAppleAPISession
        let anisette: AnisetteProvider.SignIn
    }

    private var registeredDevice = false
    private var requiresPostAuthFlow = false
    private let additionalSignIn: AdditionalSignIn?
    
    let signInHandler: SignInHandler
    let anisetteServerHandler: AnisetteServerHandler
    let skipDeviceRegistration: Bool
    let skipCertificateProvisioning: Bool
    let skipResign: Bool
    let skipHowTos: Bool
    let certificateFlow: CertificateProvisioningFlow

    init(
        context: StandaloneOperationContext,
        signInHandler: SignInHandler,
        anisetteServerHandler: AnisetteServerHandler,
        skipDeviceRegistration: Bool = false,
        skipCertificateProvisioning: Bool = false,
        skipResign: Bool = false,
        skipHowTos: Bool = false,
        additionalSignIn: AdditionalSignIn? = nil
    ) throws {
        self.additionalSignIn = additionalSignIn
        self.signInHandler = signInHandler
        self.anisetteServerHandler = anisetteServerHandler
        self.skipDeviceRegistration = skipDeviceRegistration
        self.skipCertificateProvisioning = skipCertificateProvisioning
        self.skipResign = skipResign || additionalSignIn != nil
        self.skipHowTos = skipHowTos || additionalSignIn != nil
        self.certificateFlow = CertificateProvisioningFlow(
            handler: signInHandler,
            skipCertificateProvisioning: skipCertificateProvisioning
        )

        try super.init(context: context)
        self.debugLog("""
        [SignInOperation] Initialized with options:
          • skipDeviceRegistration: \(skipDeviceRegistration)
          • skipCertificateProvisioning: \(skipCertificateProvisioning)
          • skipResign: \(skipResign)
          • skipHowTos: \(skipHowTos)
        """)
    }

    private func checkCancellation() async throws {
        try Task.checkCancellation()
        if self.isCancelled { throw OperationError.cancelled }
        if await signInHandler.isSignInCancelled { throw CancellationError() }
    }

    // Main Pipeline Execution
    override func execute(parentProgress: Progress?) async throws -> SignInResult {
        let startTime = CFAbsoluteTimeGetCurrent()
        debugLog("[SignInOperation] execute() started")
        defer {
            let elapsed = CFAbsoluteTimeGetCurrent() - startTime
            debugLog("[SignInOperation] execute() took: \(String(format: "%.3fs", elapsed))")
        }
        try await super.executePreconditionCheck(parentProgress: parentProgress)

        do {
            let authResult = try await self.startAuthentication { [weak self] progress in
                self?.setProgress(progress)
            }
            
            try await self.finalizeAuthentication(result: .success(authResult))
            self.setProgress(100)
            return authResult
        } catch {
            self.debugLog("[SignInOperation] execute caught error during authentication: \(error). Cleaning up...")
            // All pre-commit state belongs to this attempt. Never log out an
            // existing user or clear a certificate to clean up a failed login.
            try? await self.finalizeAuthentication(result: .failure(error))
            throw error
        }
    }
    
    private func startAuthentication(reportProgress: @escaping @Sendable (Int64) -> Void) async throws -> SignInResult {
        // Additional sign-ins already hold this gate. Release it before a
        // primary login's optional self-reinstall starts its own pipeline.
        let editsPrimary = additionalSignIn == nil
        if editsPrimary { try SigningOperationGate.shared.beginEditing() }
        defer { if editsPrimary { SigningOperationGate.shared.endEditing() } }
        let expected = editsPrimary ? try await SigningAccounts.primaryForSignIn() : nil
        let login = try await authenticationLoop(expectedPrimary: expected)
        let stepWeight: Int64 = self.skipDeviceRegistration ? 33 : 25
        reportProgress(stepWeight)

        try await checkCancellation()
        let team = try await fetchTeam(for: login, expectedPrimary: expected)
        let id = SigningAccountID(accountID: login.account.identifier, teamID: team.identifier)
        let authorization = try PortalAuthorization(session: login.session)
        let portal = DeveloperPortalProxy(team: team, authorization: authorization, signIn: login.anisette,
                                          isAdditionalAccount: !editsPrimary)
        try await checkCancellation()
        let result: SignInResult
        if let request = additionalSignIn {
            result = try await addAccount(request, login: login, team: team, id: id,
                                          authorization: authorization, portal: portal)
        } else {
            reportProgress(stepWeight * 2)
            result = try await provision(team: team, session: login.session, portal: portal,
                                         stepWeight: stepWeight, reportProgress: reportProgress)
            guard try await SigningAccounts.primaryForSignIn() == expected else {
                throw SigningAccountError.primaryChanged
            }
            try await checkCancellation()
            try await saveTeamAndAccount(team, appleID: login.appleID, makeActive: true)
            if let prepared = certificateFlow.pendingCertificate {
                CertificateManager.shared.activate(prepared)
            }
            AuthManager.shared.adsid = login.session.dsid
            AuthManager.shared.xcodeToken = login.session.authToken
            AuthManager.shared.currentAppleID = login.appleID
            AuthManager.shared.password = login.password
            if registeredDevice { UserDefaults.standard.isDeviceRegistered = true }
            SigningSessionChecks.shared.reset(id)
            SigningSessionChecks.shared.session(for: id).record(.connected)
        }
        await login.anisette.commit()
        return result
    }

    private func authenticationLoop(expectedPrimary: SigningAccountID?) async throws -> Login {
        let handler = self.signInHandler
        while true {
            let (appleID, password) = try await handler.credentials()
            try await checkCancellation()
            do {
                let anisette = await AnisetteProvider.beginSignIn()
                let data = try await anisette.fetch(handler: anisetteServerHandler)
                try await checkCancellation()
                let version = await AnisetteConfigManager.shared.resolvedXcodeVersion()
                let (account, session) = try await AuthManager.shared.signIn(
                    appleID: appleID, password: password, anisetteData: data, xcodeVersion: version,
                    accountRepairHandler: { url, message in
                        await handler.accountRepair(url: url, message: message)
                    },
                    verificationHandler: { request in
                        try await handler.verificationCode(for: request)
                    }
                )
                try await checkCancellation()
                guard !account.identifier.isEmpty else { throw SigningAccountError.wrongAccount }
                if let expectedPrimary, account.identifier != expectedPrimary.accountID {
                    throw SigningAccountError.primaryChanged
                }
                await handler.handleSignInResult(.success((account, session)))
                requiresPostAuthFlow = true
                return Login(appleID: appleID, password: password, account: account, session: session,
                             anisette: anisette)
            } catch SideSign.ServerError.underlyingError(code: -20970, message: _) {
                try await checkCancellation()
                throw SigningAccountError.signInRejected
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try await checkCancellation()
                await handler.handleSignInResult(.failure(error))
            }
        }
    }

    private func addAccount(_ request: AdditionalSignIn, login: Login, team: ALTTeam, id: SigningAccountID,
                            authorization: PortalAuthorization, portal: DeveloperPortalProxy) async throws -> SignInResult {
        let next = try request.directory.adding(id, reconnecting: request.reconnecting)
        let prior = try SigningVault.load(id)?.signingCertificate()
        let registration = DeviceRegistrationFlow(portal: portal)
        try await registration.registerCurrentDevice(for: team)
        try await checkCancellation()
        let certificate = try await certificateFlow.additionalCertificate(for: team, portal: portal, previous: prior)
        let record = AdditionalSigningRecord(owner: id, authorization: authorization,
                                             certificate: try certificate.unencryptedP12Data())
        guard try record.signingCertificate().serialNumber == certificate.serialNumber else {
            throw SigningAccountError.changedCertificate
        }
        guard try await SigningAccounts.currentDirectory() == request.directory else {
            throw SigningAccountError.primaryChanged
        }
        try await checkCancellation()
        try await saveTeamAndAccount(team, appleID: login.appleID, makeActive: false)
        try SigningAccounts.store(record, in: next)
        return SignInResult(team: team, certificate: certificate, session: login.session)
    }

    private func provision(team: ALTTeam,
                           session: ALTAppleAPISession,
                           portal: DeveloperPortalProxy,
                           stepWeight: Int64,
                           reportProgress: @escaping @Sendable (Int64) -> Void) async throws -> SignInResult
    {
        try await checkCancellation()

        // 1. Resolve Certificate (Custom vs Developer Portal)
        self.verboseLog("[SignInOperation] Resolving signing certificate...")
        let resolvedCertificate: ALTCertificate?
        if let certificate = try await self.certificateFlow.resolveCertificate(for: team, portal: portal) {
            self.debugLog("[SignInOperation] Resolved signing certificate (serial: \(certificate.serialNumber)).")
            resolvedCertificate = certificate
        } else {
            self.debugLog("[SignInOperation] Certificate resolution skipped by user.")
            await self.signInHandler.showCertificateSkipAcknowledgment()
            resolvedCertificate = nil
        }

        // 2. Register Current Device
        if !self.skipDeviceRegistration {
            self.verboseLog("[SignInOperation] Registering current device...")
            try await checkCancellation()
            let registration = DeviceRegistrationFlow(handler: signInHandler, portal: portal)
            if try await registration.registerCurrentDevice(for: team) != nil {
                registeredDevice = true
                reportProgress(stepWeight * 3)
            } else {
                self.debugLog("[SignInOperation] Device registration skipped by user.")
                await self.signInHandler.showDeviceRegistrationSkipAcknowledgment()
            }
        }

        return SignInResult(
            team: team,
            certificate: resolvedCertificate,
            session: session
        )
    }
    
    private func finalizeAuthentication(result: Result<SignInResult, Error>) async throws {
        self.verboseLog("[SignInOperation] finalizeAuthentication: Starting cleanup...")
        
        switch result {
            case .failure(let error):
                self.debugLog("[SignInOperation] finalizeAuthentication: Failure result - \(error.localizedDescription)")
                await self.signInHandler.complete()
                self.verboseLog("[SignInOperation] finalizeAuthentication: invoked auth complete for .failure case...")
                
            case .success(let result):
                let team = result.team
                let certificate = result.certificate
                let session = result.session

                self.verboseLog("[SignInOperation] finalizeAuthentication: Authentication Success for team \(team.identifier) account.")
                
                var didResign = false
                if !self.skipResign,
                   let signingCertificate = certificate,
                   !self.skipCertificateProvisioning,
                   UserDefaults.standard.isDeviceRegistered
                {
                    let resignFlow = CodeSignValidationFlow(handler: self.signInHandler)
                    didResign = try await resignFlow.validateAndResignIfNeeded(
                        team: team,
                        certificate: signingCertificate,
                        portalCertificates: self.certificateFlow.portalCertificates,
                        context: self.context
                    )
                    self.verboseLog("[SignInOperation] finalizeAuthentication: didResign = \(didResign)")
                }
                
                if !self.skipHowTos && !didResign && self.requiresPostAuthFlow {
                    await self.signInHandler.resolvePostAuth()
                    self.verboseLog("[SignInOperation] finalizeAuthentication: post auth flow completed...")
                }
                
                await self.signInHandler.complete()
                self.verboseLog("[SignInOperation] finalizeAuthentication: invoked auth complete for .success case...")
        }
    }
}

// Persistence Helpers
private extension SignInOperation {

    private func saveTeamAndAccount(_ altTeam: ALTTeam, appleID: String, makeActive: Bool) async throws {
        let context = self.context.dbBackgroundContext
        try await context.perform {
            let account: Account
            let team: Team
            
            let accountIdentifier = altTeam.account?.identifier ?? altTeam.identifier
            if let tempAccount = Account.first(satisfying: NSPredicate(format: "%K == %@", #keyPath(Account.identifier), accountIdentifier), in: context) {
                account = tempAccount
            } else if let altAccount = altTeam.account {
                account = Account(altAccount, context: context)
            } else {
                let altAccount = ALTAccount(appleID: appleID, identifier: accountIdentifier)
                account = Account(altAccount, context: context)
            }
            
            if let tempTeam = Team.first(satisfying: NSPredicate(format: "%K == %@", #keyPath(Team.identifier), altTeam.identifier), in: context) {
                if (!makeActive && tempTeam.isActiveTeam) || tempTeam.account?.identifier != accountIdentifier {
                    throw SigningAccountError.wrongAccount
                }
                team = tempTeam
            } else {
                team = Team(altTeam, account: account, context: context)
            }
            
            if let altAccount = altTeam.account {
                account.update(account: altAccount)
            }

            account.appleID = appleID
            
            team.update(team: altTeam)
            
            if makeActive {
                // Account
                account.isActiveAccount = true
                let otherAccountsFetchRequest = Account.fetchRequest() as NSFetchRequest<Account>
                otherAccountsFetchRequest.predicate = NSPredicate(format: "%K != %@", #keyPath(Account.identifier), account.identifier)
                let otherAccounts = try context.fetch(otherAccountsFetchRequest)
                for otherAccount in otherAccounts {
                    otherAccount.isActiveAccount = false
                }

                // Team
                team.isActiveTeam = true
                let otherTeamsFetchRequest = Team.fetchRequest() as NSFetchRequest<Team>
                otherTeamsFetchRequest.predicate = NSPredicate(format: "%K != %@", #keyPath(Team.identifier), team.identifier)
                let otherTeams = try context.fetch(otherTeamsFetchRequest)
                for otherTeam in otherTeams {
                    otherTeam.isActiveTeam = false
                }
            }
            try Task.checkCancellation()
            try context.save()
            if makeActive {
                let hasAppLimit = team.type == .free && ProcessInfo.processInfo.sparseRestorePatched
                UserDefaults.standard.activeAppsLimit = hasAppLimit ? InstalledApp.freeAccountActiveAppsLimit : nil
            }
        }
    }

    private func fetchTeam(for login: Login, expectedPrimary: SigningAccountID?) async throws -> ALTTeam {
        // Use the pending session, never the previously saved primary's credentials.
        let teams = try await ALTAppleAPI.shared.fetchTeams(for: login.account, session: login.session)
            .filter { $0.type != .unknown && !$0.identifier.isEmpty }
        try await checkCancellation()
        let selection: SigningTeamSelection
        do {
            selection = try SigningTeamSelection.choose(accountID: login.account.identifier,
                                                         teamIDs: teams.map(\.identifier),
                                                         reconnecting: expectedPrimary ?? additionalSignIn?.reconnecting)
        } catch SigningAccountError.wrongAccount where expectedPrimary != nil {
            throw SigningAccountError.primaryChanged
        }
        var team: ALTTeam
        switch selection {
        case .use(let identifier):
            guard let match = teams.first(where: { $0.identifier == identifier }) else {
                throw SigningAccountError.wrongAccount
            }
            team = match
        case .ask:
            team = try await signInHandler.resolveTeam(teams)
        }
        guard teams.contains(team), team.account == nil || team.account?.identifier == login.account.identifier else {
            throw SigningAccountError.wrongAccount
        }
        team.account = login.account
        return team
    }
}
