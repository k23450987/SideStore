import UIKit
import SideSign

extension SigningAccountInfo {
    var accountTypeLabel: String {
        team.type == .free ? team.type.localizedDescription : team.type.displayName
    }
}

/// One pinned primary row and up to four additional rows share the same snapshot.
@MainActor
final class SigningAccountsSection {
    private weak var settings: SettingsViewController?
    private weak var details: SigningAccountDetailsViewController?
    private var teamID: String?
    private var accounts = [SigningAccountInfo]()
    private var loadTask: Task<Void, Never>?
    private var loadFailed = false
    private var busy = false

    init(settings: SettingsViewController) {
        self.settings = settings
    }

    var title: String {
        let label = signingText("Additional Accounts").uppercased()
        return "\(label)  ·  \(accounts.dropFirst().count)/\(SigningDirectory.limit - 1)"
    }

    var isVisible: Bool { !accounts.isEmpty }

    var rowCount: Int {
        min(accounts.count, SigningDirectory.limit - 1)
    }

    func cancelChecks() { loadTask?.cancel() }

    func reset() {
        loadTask?.cancel()
        teamID = nil
        accounts.removeAll()
        loadFailed = false
    }

    func reload(for teamID: String) {
        if self.teamID != teamID { reset() }
        self.teamID = teamID
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            do {
                let directory = try await SigningAccounts.currentDirectory()
                guard directory.primary.teamID == teamID else { throw SigningAccountError.primaryChanged }
                let snapshot = try await SigningAccounts.accounts(in: directory)
                guard !Task.isCancelled else { return }
                self?.accounts = snapshot
                self?.loadFailed = false
                self?.settings?.tableView.reloadData()
                // Show local accounts immediately. A slow team must not hold up
                // the status of another one or prevent managing the list.
                await withTaskGroup(of: Void.self) { group in
                    for account in snapshot where account.session?.needsCheck() == true {
                        group.addTask { await account.verifyIfNeeded() }
                    }
                    for await _ in group {
                        guard !Task.isCancelled else { return }
                        self?.settings?.tableView.reloadData()
                        self?.details?.refreshStatus()
                    }
                }
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.accounts.removeAll()
                self.loadFailed = true
                self.settings?.tableView.reloadData()
            }
        }
    }

    func cell(in tableView: UITableView, at row: Int, primary: Bool) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: SigningAccountRow.reuseIdentifier) as? SigningAccountRow
            ?? SigningAccountRow()
        cell.style = primary || rowCount == 1 ? .single : (row == 0 ? .top : (row == rowCount - 1 ? .bottom : .middle))
        let index = primary ? 0 : row + 1
        if primary && (teamID == nil || accounts.first?.status == .signedOut) {
            cell.configure(title: signingText("Login Primary"), detail: nil, icon: "chevron.forward", login: true)
        } else if accounts.isEmpty {
            cell.configure(title: loadFailed ? signingText("Retry Loading Accounts") : signingText("Loading Accounts…"),
                           detail: nil, icon: loadFailed ? "arrow.clockwise" : nil)
        } else if index < accounts.count {
            let account = accounts[index]
            let status = account.status
            let pending = primary && settings?.primarySetupPending == true && status == .connected
            let count = account.apps.count == 1 ? signingText("1 app") : "\(account.apps.count) " + signingText("apps")
            let message = pending ? signingText("Finish Setup") : status.title
            cell.configure(title: account.email, detail: [account.accountTypeLabel, message, count].joined(separator: " · "),
                           icon: "chevron.forward", warning: pending || status == .signInRequired || status == .verificationFailed)
        } else {
            cell.configure(title: signingText("Add Apple Account"), detail: nil, icon: "plus.circle")
        }
        return cell
    }

    func select(row: Int, primary: Bool) {
        guard !busy, let settings, settings.presentedViewController == nil else { return }
        if primary && (teamID == nil || accounts.first?.status == .signedOut) {
            settings.reconnectPrimaryAccount()
            return
        }
        guard !accounts.isEmpty else {
            if loadFailed, let teamID { reload(for: teamID) }
            return
        }
        let index = primary ? 0 : row + 1
        guard index < accounts.count else {
            if accounts.count < SigningDirectory.limit { signIn(reconnecting: nil) }
            return
        }
        let account = accounts[index]
        let controller = SigningAccountDetailsViewController(
            account: account, setupPending: primary && settings.primarySetupPending,
            canSignOutAll: SigningAccounts.configured && (primary || accounts.first?.status == .signedOut)
                && accounts.contains { $0.session != nil }
        ) { [weak self, weak settings] action in
            guard let self, let settings else { return }
            switch action {
            case .setup: settings.finishPrimarySetup()
            case .signIn:
                if primary { settings.reconnectPrimaryAccount() }
                else { self.signIn(reconnecting: account.id) }
            case .signOut:
                if primary {
                    if SigningAccounts.configured { self.confirmSignOut(all: false) }
                    else { settings.signOutPrimaryAccount() }
                } else {
                    self.performAction { try await SigningAccounts.disconnect(account.id, remove: false) }
                }
            case .signOutAll: self.confirmSignOut(all: true)
            case .remove: self.confirmRemoval(account)
            }
        }
        details = controller
        controller.presentSettingsSheet(from: settings, expanded: true)
    }

    private func performAction(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        cancelChecks()
        Task {
            defer {
                busy = false
                settings?.signingAccountsDidChange()
            }
            do {
                try await action()
            } catch is CancellationError {
                return
            } catch {
                let alert = UIAlertController(title: signingText("Signing Accounts"),
                                              message: error.localizedDescription, preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: signingText("OK"), style: .default))
                settings?.present(alert, animated: true)
            }
        }
    }

    private func confirmSignOut(all: Bool) {
        guard !busy, let settings else { return }
        guard let directory = try? SigningAccounts.savedDirectory() else {
            ToastView(error: SigningAccountError.invalidDirectory).show(in: settings)
            return
        }
        let title = all ? signingText("Sign Out All Accounts") : signingText("Sign Out of Primary Account")
        let message = all
            ? signingText("All accounts will need to sign in again. Signing keys and app assignments will be kept.")
            : signingText("Other accounts can still refresh their apps. Sign in with the same primary account to refresh SideStore and its apps.")
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: signingText("Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: signingText("Sign Out"), style: .destructive) { _ in
            self.performAction {
                try await SigningAccounts.signOutPrimary(in: directory, includingAdditional: all)
            }
        })
        settings.present(alert, animated: true)
    }

    private func signIn(reconnecting id: SigningAccountID?) {
        guard let settings else { return }
        performAction {
            try await SigningAccounts.signIn(from: settings, reconnecting: id)
        }
    }

    private func confirmRemoval(_ account: SigningAccountInfo) {
        let alert = UIAlertController(title: account.email,
            message: signingText("This deletes the local sign-in and private signing key for this account. It does not revoke certificates at Apple."),
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: signingText("Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: signingText("Remove Account"), style: .destructive) { _ in
            self.performAction { try await SigningAccounts.disconnect(account.id, remove: true) }
        })
        settings?.present(alert, animated: true)
    }
}

extension SigningSessionStatus {
    var title: String {
        switch self {
        case .unchecked: return signingText("Checking…")
        case .connected: return signingText("Connected")
        case .signInRequired: return signingText("Sign In Required")
        case .verificationFailed: return signingText("Verification Failed")
        case .signedOut: return signingText("Signed Out")
        }
    }
}

private final class SigningAccountRow: InsetGroupTableViewCell {
    static let reuseIdentifier = "SigningAccountRow"
    private let titleLabel = UILabel()
    private let detailLabel = UILabel()
    private let iconView = UIImageView()
    private let loginIcon = UIImageView(image: UIImage(systemName: "person"))

    init() {
        super.init(style: .default, reuseIdentifier: Self.reuseIdentifier)
        backgroundColor = .clear
        backgroundConfiguration = .clear()
        contentView.backgroundColor = .clear
        titleLabel.textColor = .white
        titleLabel.numberOfLines = 0
        titleLabel.lineBreakMode = .byCharWrapping
        detailLabel.numberOfLines = 0
        loginIcon.tintColor = .white
        loginIcon.contentMode = .scaleAspectFit
        loginIcon.setContentHuggingPriority(.required, for: .horizontal)
        loginIcon.setContentCompressionResistancePriority(.required, for: .horizontal)
        detailLabel.font = .preferredFont(forTextStyle: .footnote)
        titleLabel.adjustsFontForContentSizeCategory = true
        detailLabel.adjustsFontForContentSizeCategory = true
        iconView.tintColor = UIColor.white.withAlphaComponent(0.75)
        iconView.contentMode = .scaleAspectFit
        let labels = UIStackView(arrangedSubviews: [titleLabel, detailLabel])
        labels.axis = .vertical
        labels.spacing = 2
        let row = UIStackView(arrangedSubviews: [loginIcon, labels, iconView])
        row.alignment = .center
        row.spacing = 12
        row.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(row)
        let minimum = contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: 60)
        minimum.priority = .defaultHigh
        NSLayoutConstraint.activate([
            minimum,
            row.topAnchor.constraint(greaterThanOrEqualTo: contentView.topAnchor, constant: 10),
            row.bottomAnchor.constraint(lessThanOrEqualTo: contentView.bottomAnchor, constant: -10),
            row.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 30),
            row.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -30),
            row.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 21),
            iconView.heightAnchor.constraint(equalToConstant: 21)
        ])
        isAccessibilityElement = true
    }

    required init?(coder: NSCoder) { nil }

    func configure(title: String, detail: String?, icon: String?, warning: Bool = false, login: Bool = false) {
        loginIcon.isHidden = !login
        titleLabel.font = .preferredFont(forTextStyle: login ? .headline : .body)
        titleLabel.text = title
        detailLabel.text = detail
        detailLabel.textColor = warning ? .systemYellow : UIColor.white.withAlphaComponent(0.75)
        detailLabel.isHidden = detail == nil
        iconView.image = icon.flatMap { UIImage(systemName: $0) }
        isSelectable = icon != nil
        accessibilityLabel = title
        accessibilityValue = detail
        accessibilityTraits = isSelectable ? .button : .staticText
    }
}
