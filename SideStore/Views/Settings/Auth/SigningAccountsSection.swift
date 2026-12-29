import UIKit

/// Settings uses a static table. Keep the primary account and its verification
/// row intact and supply only the rows of the new signing accounts section.
@MainActor
final class SigningAccountsSection {
    private weak var settings: SettingsViewController?
    private var teamID: String?
    private var accounts = [SigningAccountInfo]()
    private var loadTask: Task<Void, Never>?
    private var loadFailed = false
    private var busy = false

    init(settings: SettingsViewController) {
        self.settings = settings
    }

    var title: String {
        let label = signingText("Signing Accounts").uppercased()
        return accounts.isEmpty ? label : "\(label)  ·  \(accounts.count)/\(SigningDirectory.limit)"
    }

    var rowCount: Int {
        min(accounts.count + 1, SigningDirectory.limit)
    }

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
                guard !Task.isCancelled, let self else { return }
                self.accounts = snapshot
                self.loadFailed = false
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.accounts.removeAll()
                self.loadFailed = true
            }
            self?.settings?.tableView.reloadData()
        }
    }

    func height(at row: Int) -> CGFloat {
        let height: CGFloat = row < accounts.count ? 64 : 51
        return UIFontMetrics.default.scaledValue(for: height)
    }

    func cell(in tableView: UITableView, at row: Int) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: SigningAccountRow.reuseIdentifier) as? SigningAccountRow
            ?? SigningAccountRow()
        cell.style = rowCount == 1 ? .single : (row == 0 ? .top : (row == rowCount - 1 ? .bottom : .middle))
        if accounts.isEmpty {
            cell.configure(title: loadFailed ? signingText("Retry Loading Accounts") : signingText("Loading Accounts…"),
                           detail: nil, icon: loadFailed ? "arrow.clockwise" : nil)
        } else if row < accounts.count {
            let account = accounts[row]
            let role = account.isPrimary ? signingText("Primary") : signingText("Additional")
            let status = account.connected ? role : signingText("Sign In Again")
            let count = account.apps.count == 1 ? signingText("1 app") : "\(account.apps.count) " + signingText("apps")
            cell.configure(title: account.email, detail: [status, account.id.teamID, count].joined(separator: " · "),
                           icon: "chevron.forward", warning: !account.connected)
        } else {
            cell.configure(title: signingText("Add Apple Account"), detail: nil, icon: "plus.circle")
        }
        return cell
    }

    func select(row: Int) {
        guard !busy, let settings, let teamID, settings.presentedViewController == nil else { return }
        guard !accounts.isEmpty else {
            if loadFailed { reload(for: teamID) }
            return
        }
        guard row < accounts.count else {
            if accounts.count < SigningDirectory.limit { signIn(reconnecting: nil) }
            return
        }
        let account = accounts[row]
        var lines = [account.team.name, account.id.teamID]
        if !account.apps.isEmpty { lines.append("\n" + account.apps.joined(separator: "\n")) }
        if !account.isPrimary {
            lines.append("\n" + signingText("Signing out keeps the signing key and app assignments. Remove an account only after its apps have been removed."))
        }
        let sheet = UIAlertController(title: account.email, message: lines.joined(separator: "\n"), preferredStyle: .alert)
        sheet.addAction(UIAlertAction(title: signingText("View App IDs"), style: .default) { [weak settings] _ in
            guard let settings else { return }
            AppIDsViewController.presentAccount(account.id, from: settings)
        })
        if !account.isPrimary {
            sheet.addAction(UIAlertAction(title: signingText("Sign In Again"), style: .default) { _ in
                self.signIn(reconnecting: account.id)
            })
            if account.connected {
                sheet.addAction(UIAlertAction(title: signingText("Sign Out"), style: .default) { _ in
                    self.performAction { try await SigningAccounts.disconnect(account.id, remove: false) }
                })
            }
            if account.apps.isEmpty {
                sheet.addAction(UIAlertAction(title: signingText("Remove Account"), style: .destructive) { _ in
                    self.confirmRemoval(account)
                })
            }
        }
        sheet.addAction(UIAlertAction(title: signingText("Done"), style: .cancel))
        settings.present(sheet, animated: true)
    }

    private func performAction(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        Task {
            defer {
                busy = false
                if let teamID { reload(for: teamID) }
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

private final class SigningAccountRow: InsetGroupTableViewCell {
    static let reuseIdentifier = "SigningAccountRow"
    private let titleLabel = UILabel()
    private let detailLabel = UILabel()
    private let iconView = UIImageView()

    init() {
        super.init(style: .default, reuseIdentifier: Self.reuseIdentifier)
        backgroundColor = .clear
        backgroundConfiguration = .clear()
        contentView.backgroundColor = .clear
        titleLabel.font = .preferredFont(forTextStyle: .body)
        titleLabel.textColor = .white
        titleLabel.lineBreakMode = .byTruncatingMiddle
        detailLabel.font = .preferredFont(forTextStyle: .footnote)
        titleLabel.adjustsFontForContentSizeCategory = true
        detailLabel.adjustsFontForContentSizeCategory = true
        iconView.tintColor = UIColor.white.withAlphaComponent(0.75)
        iconView.contentMode = .scaleAspectFit
        let labels = UIStackView(arrangedSubviews: [titleLabel, detailLabel])
        labels.axis = .vertical
        labels.spacing = 2
        let row = UIStackView(arrangedSubviews: [labels, iconView])
        row.alignment = .center
        row.spacing = 12
        row.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 30),
            row.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -30),
            row.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 21),
            iconView.heightAnchor.constraint(equalToConstant: 21)
        ])
        isAccessibilityElement = true
    }

    required init?(coder: NSCoder) { nil }

    func configure(title: String, detail: String?, icon: String?, warning: Bool = false) {
        titleLabel.text = title
        detailLabel.text = detail
        detailLabel.textColor = warning ? .systemOrange : UIColor.white.withAlphaComponent(0.75)
        detailLabel.isHidden = detail == nil
        iconView.image = icon.flatMap { UIImage(systemName: $0) }
        isSelectable = icon != nil
        accessibilityLabel = title
        accessibilityValue = detail
        accessibilityTraits = isSelectable ? .button : .staticText
    }
}
