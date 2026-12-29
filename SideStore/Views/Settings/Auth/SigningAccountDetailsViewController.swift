import CoreData
import SideSign
import UIKit

/// Show the selected team's snapshot without changing the primary account.
final class SigningAccountDetailsViewController: UITableViewController {
    enum Action {
        case setup, signIn, signOut, signOutAll, remove

        var title: String {
            switch self {
            case .setup: return signingText("Finish Setup")
            case .signIn: return signingText("Sign In Again")
            case .signOut: return signingText("Sign Out")
            case .signOutAll: return signingText("Sign Out All Accounts")
            case .remove: return signingText("Remove Account")
            }
        }
    }

    private enum Row {
        case identity, value(String, String), appIDs, app(SigningAccountApp), action(Action)
    }

    private struct Section {
        var header: String?
        var footer: String?
        let rows: [Row]
    }

    private let account: SigningAccountInfo
    private let setupPending: Bool
    private let canSignOutAll: Bool
    private let performAction: (Action) -> Void
    private var sections = [Section]()
    private var verification: Task<Void, Never>?
    private let remainingTime: DateComponentsFormatter = {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.day, .hour, .minute]
        formatter.maximumUnitCount = 1
        formatter.unitsStyle = .full
        return formatter
    }()

    init(account: SigningAccountInfo, setupPending: Bool, canSignOutAll: Bool,
         performAction: @escaping (Action) -> Void) {
        self.account = account
        self.setupPending = setupPending
        self.canSignOutAll = canSignOutAll
        self.performAction = performAction
        #if os(tvOS)
        super.init(style: .grouped)
        #else
        super.init(style: .insetGrouped)
        #endif
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = account.isPrimary ? signingText("Primary Account") : signingText("Additional Account")
        tableView.backgroundColor = .settingsBackground
        #if !os(tvOS)
        tableView.separatorColor = UIColor.white.withAlphaComponent(0.22)
        #endif
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 52
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "Detail")
        tableView.register(AccountAppCell.self, forCellReuseIdentifier: "App")
        navigationItem.rightBarButtonItem = UIBarButtonItem(barButtonSystemItem: .done, target: self, action: #selector(done))
        navigationItem.rightBarButtonItem?.tintColor = .white
        #if !os(tvOS)
        let appearance = UINavigationBarAppearance()
        appearance.configureWithOpaqueBackground()
        appearance.backgroundColor = .settingsBackground
        appearance.titleTextAttributes = [.foregroundColor: UIColor.white]
        navigationItem.standardAppearance = appearance
        navigationItem.scrollEdgeAppearance = appearance
        #endif
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        refreshStatus()
        // A full-height sheet can hide Settings and cancel its status updates.
        guard account.session?.needsCheck() == true else { return }
        verification = Task { [weak self, account] in
            await account.verifyIfNeeded()
            guard !Task.isCancelled else { return }
            self?.refreshStatus()
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        verification?.cancel()
    }

    @objc private func done() {
        dismiss(animated: true)
    }

    func refreshStatus() {
        guard isViewLoaded else { return }
        let type = account.team.type == .free ? account.team.type.localizedDescription : account.team.type.displayName
        var info: [Row] = [.identity, .value(signingText("Name"), account.team.name),
                           .value(signingText("Type"), type), .value(signingText("Team ID"), account.id.teamID)]
        if account.connected { info.append(.appIDs) }
        sections = [Section(rows: info)]
        if !account.apps.isEmpty {
            let heading = signingText("Apps").uppercased() + "  ·  \(account.apps.count)"
            sections.append(Section(header: heading, rows: account.apps.map(Row.app)))
        }
        var actions: [Row] = []
        if setupPending && account.connected { actions.append(.action(.setup)) }
        if !account.isPrimary || !account.connected || account.status == .verificationFailed {
            actions.append(.action(.signIn))
        }
        if account.session != nil { actions.append(.action(.signOut)) }
        if canSignOutAll { actions.append(.action(.signOutAll)) }
        if !account.isPrimary && account.apps.isEmpty { actions.append(.action(.remove)) }
        let footer = account.isPrimary ? nil : signingText("Signing out keeps the signing key and app assignments.")
        sections.append(Section(footer: footer, rows: actions))
        tableView.reloadData()
    }

    override func numberOfSections(in tableView: UITableView) -> Int { sections.count }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        sections[section].rows.count
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        sections[section].header
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        sections[section].footer
    }

    override func tableView(_ tableView: UITableView, willDisplayHeaderView view: UIView, forSection section: Int) {
        (view as? UITableViewHeaderFooterView)?.textLabel?.textColor = UIColor.white.withAlphaComponent(0.8)
    }

    override func tableView(_ tableView: UITableView, willDisplayFooterView view: UIView, forSection section: Int) {
        (view as? UITableViewHeaderFooterView)?.textLabel?.textColor = UIColor.white.withAlphaComponent(0.8)
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let row = sections[indexPath.section].rows[indexPath.row]
        let identifier: String
        if case .app = row { identifier = "App" } else { identifier = "Detail" }
        let cell = tableView.dequeueReusableCell(withIdentifier: identifier, for: indexPath)
        cell.backgroundColor = UIColor.white.withAlphaComponent(0.2)
        cell.accessoryView = nil
        cell.selectionStyle = .none
        cell.accessibilityTraits = .staticText
        var content = UIListContentConfiguration.valueCell()
        var textColor = UIColor.white
        var detailColor = UIColor.white.withAlphaComponent(0.82)
        switch row {
        case .identity:
            content = .subtitleCell()
            content.image = UIImage(systemName: "person", withConfiguration: UIImage.SymbolConfiguration(pointSize: 27))
            content.text = account.email
            content.textProperties.font = .preferredFont(forTextStyle: .headline)
            content.textProperties.lineBreakMode = .byCharWrapping
            let status = account.status
            content.secondaryText = status == .connected ? "✓ " + status.title : status.title
            detailColor = status == .connected ? .systemMint :
                (status == .unchecked ? .white : .systemYellow)
            content.directionalLayoutMargins.top = 14
            content.directionalLayoutMargins.bottom = 14
        case .value(let name, let value):
            content.text = name
            content.secondaryText = value
        case .appIDs:
            content = .cell()
            content.image = UIImage(systemName: "square.grid.2x2")
            content.text = signingText("View App IDs")
            content.textProperties.font = .preferredFont(forTextStyle: .headline)
            let arrow = UIImageView(image: UIImage(systemName: "chevron.forward"))
            arrow.tintColor = UIColor.white.withAlphaComponent(0.8)
            cell.accessoryView = arrow
            cell.selectionStyle = .default
            cell.accessibilityTraits = .button
        case .app(let app):
            content.text = app.name
            content.textProperties.font = .preferredFont(forTextStyle: .headline)
            content.image = UIImage(systemName: "app")
            let size = CGSize(width: 32, height: 32)
            content.imageProperties.maximumSize = size
            content.imageProperties.reservedLayoutSize = size
            content.imageProperties.cornerRadius = 7
            let remaining = app.expiration.timeIntervalSinceNow
            if remaining <= 0 {
                content.secondaryText = signingText("Expired")
                detailColor = .systemYellow
            } else {
                content.secondaryText = remainingTime.string(from: remaining)
            }
            (cell as? AccountAppCell)?.loadIcon(for: app.objectID)
        case .action(let action):
            content = .cell()
            content.text = action.title
            content.textProperties.alignment = .center
            content.textProperties.font = .preferredFont(forTextStyle: .headline)
            if action == .signOut || action == .signOutAll || action == .remove {
                textColor = UIColor(red: 1, green: 0.77, blue: 0.77, alpha: 1)
            }
            cell.selectionStyle = .default
            cell.accessibilityTraits = .button
        }
        content.textProperties.numberOfLines = 0
        content.secondaryTextProperties.numberOfLines = 0
        content.textProperties.color = textColor
        content.secondaryTextProperties.color = detailColor
        content.imageProperties.tintColor = .white
        cell.contentConfiguration = content
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        switch sections[indexPath.section].rows[indexPath.row] {
        case .appIDs:
            AppIDsViewController.presentAccount(account.id, from: self)
        case .action(let action):
            dismiss(animated: true) { [performAction] in performAction(action) }
        default: break
        }
    }
}

private final class AccountAppCell: UITableViewCell {
    private var iconTask: Task<Void, Never>?

    override func prepareForReuse() {
        super.prepareForReuse()
        iconTask?.cancel()
    }

    func loadIcon(for id: NSManagedObjectID) {
        iconTask?.cancel()
        iconTask = Task { @MainActor [weak self] in
            let context = DatabaseManager.shared.viewContext
            guard let app = try? context.existingObject(with: id) as? InstalledApp, !app.isDeleted,
                  let icon = try? await app.loadIcon(), !Task.isCancelled,
                  var content = self?.contentConfiguration as? UIListContentConfiguration else { return }
            content.image = icon.withRenderingMode(.alwaysOriginal)
            self?.contentConfiguration = content
        }
    }
}
