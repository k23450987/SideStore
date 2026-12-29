//
//  AppIDsViewController.swift
//  AltStore
//
//  Created by Riley Testut on 1/27/20.
//  Copyright © 2020 Riley Testut. All rights reserved.
//

@preconcurrency import UIKit
import SideSign

final class AppIDsViewController: UICollectionViewController {
    static let didDismissNotification = Notification.Name("AppIDsViewControllerDidDismissNotification")

    private struct Section {
        let account: SigningAccountInfo
        var list: SigningAppIDList
    }

    private var selectedAccount: SigningAccountID?
    private var sections = [Section]()
    private var refreshTask: Task<Void, Never>?
    @IBOutlet var activityIndicatorBarButtonItem: UIBarButtonItem!

    static func presentAccount(_ id: SigningAccountID, from presenter: UIViewController) {
        let storyboard = UIStoryboard(name: "Main", bundle: nil)
        guard let navigation = storyboard.instantiateViewController(withIdentifier: "AppIDsNavigation") as? UINavigationController,
              let controller = navigation.viewControllers.first as? AppIDsViewController else { return }
        controller.selectedAccount = id
        presenter.present(navigation, animated: true)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationController?.additionalSafeAreaInsets.top = 20
        // The storyboard's unwind segue only exists when opened from My Apps.
        if selectedAccount != nil {
            navigationItem.rightBarButtonItem = UIBarButtonItem(barButtonSystemItem: .done, target: self,
                                                                action: #selector(closeAppIDs))
        }
        #if !os(tvOS)
        let refresh = UIRefreshControl()
        refresh.addTarget(self, action: #selector(fetchAppIDs), for: .valueChanged)
        collectionView.alwaysBounceVertical = true
        collectionView.refreshControl = refresh
        #endif
        fetchAppIDs()
    }

    @objc private func closeAppIDs() {
        dismiss(animated: true)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        refreshTask?.cancel()
        if selectedAccount == nil {
            NotificationCenter.default.post(name: Self.didDismissNotification, object: self)
        }
    }

    @objc private func fetchAppIDs() {
        guard refreshTask == nil else { return }
        activityIndicatorBarButtonItem.isIndicatingActivity = true
        navigationItem.leftBarButtonItem = activityIndicatorBarButtonItem
        refreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.refreshTask = nil
                self.activityIndicatorBarButtonItem.isIndicatingActivity = false
                self.navigationItem.leftBarButtonItem = nil
                #if !os(tvOS)
                self.collectionView.refreshControl?.endRefreshing()
                #endif
            }
            do {
                try await self.loadAccounts()
            } catch is CancellationError {
                return
            } catch {
                self.sections.removeAll()
                self.collectionView.reloadData()
                ToastView(error: error).show(in: self)
            }
        }
    }

    private func loadAccounts() async throws {
        let directory = try await SigningAccounts.currentDirectory()
        let owners = try directory.appIDOwners(selected: selectedAccount)
        let accounts = try await SigningAccounts.accounts(in: directory)
        try Task.checkCancellation()
        sections = accounts.filter { owners.contains($0.id) }.map { account in
            Section(account: account, list: SigningAppIDList(owner: account.id,
                    free: account.team.type == .free, connected: account.connected))
        }
        collectionView.reloadData()

        // Publish one section at a time. A signed-out or unavailable account
        // never blocks the remaining accounts or borrows the primary session.
        for index in sections.indices {
            try Task.checkCancellation()
            let account = sections[index].account
            guard account.connected else { continue }
            if account.isPrimary, let cached = try? await SigningAppIDLoader.cachedPrimary(account.id) {
                try Task.checkCancellation()
                try sections[index].list.update(cached, for: account.id, cached: true)
                collectionView.reloadData()
            }
            do {
                let entries = try await SigningAppIDLoader.fetch(for: account)
                try Task.checkCancellation()
                try sections[index].list.update(entries, for: account.id)
            } catch {
                try Task.checkCancellation()
                sections[index].list.markUnavailable()
                if sections.count == 1 { ToastView(error: error).show(in: self) }
            }
            collectionView.reloadData()
        }
    }

    override func numberOfSections(in collectionView: UICollectionView) -> Int {
        sections.count
    }

    override func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        sections[section].list.entries.count
    }

    override func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let section = sections[indexPath.section]
        let teamID = section.account.id.teamID
        let appID = section.list.entries[indexPath.item]
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "Cell", for: indexPath) as! AppBannerCollectionViewCell
        cell.tintColor = .altPrimary
        cell.contentView.preservesSuperviewLayoutMargins = false
        cell.contentView.layoutMargins = UIEdgeInsets(top: 0, left: self.view.layoutMargins.left, bottom: 0, right: self.view.layoutMargins.right)

        cell.bannerView.iconImageView.isHidden = true
        cell.bannerView.button.isIndicatingActivity = false

        cell.bannerView.buttonLabel.text = NSLocalizedString("Expires in", comment: "")

        let attributedAccessibilityLabel = NSMutableAttributedString(string: appID.name + ". ")

        if let expirationDate = appID.expirationDate
        {
            cell.bannerView.button.isHidden = false
            cell.bannerView.button.isUserInteractionEnabled = false

            cell.bannerView.buttonLabel.isHidden = false

            let currentDate = Date()

            let formatter = DateComponentsFormatter()
            formatter.unitsStyle = .full
            formatter.includesApproximationPhrase = false
            formatter.includesTimeRemainingPhrase = false
            formatter.allowedUnits = [.minute, .hour, .day]
            formatter.maximumUnitCount = 1

            let timeInterval = formatter.string(from: currentDate, to: expirationDate)
            let timeIntervalText = timeInterval ?? NSLocalizedString("Unknown", comment: "")
            cell.bannerView.button.setTitle(timeIntervalText.uppercased(), for: .normal)

            attributedAccessibilityLabel.mutableString.append(timeIntervalText)
        }
        else
        {
            cell.bannerView.button.isHidden = true
            cell.bannerView.button.isUserInteractionEnabled = true

            cell.bannerView.buttonLabel.isHidden = true
        }

        cell.bannerView.titleLabel.text = appID.name
        cell.bannerView.subtitleLabel.text = appID.bundleIdentifier
        cell.bannerView.subtitleLabel.numberOfLines = 2
        cell.bannerView.subtitleLabel.minimumScaleFactor = 1.0 // Disable font shrinking

        let attributedBundleIdentifier = NSMutableAttributedString(string: appID.bundleIdentifier.lowercased(), attributes: [.accessibilitySpeechPunctuation: true])

        if let range = attributedBundleIdentifier.string.range(of: teamID.lowercased())
        {
            let nsRange = NSRange(range, in: attributedBundleIdentifier.string)
            attributedBundleIdentifier.addAttributes([.accessibilitySpeechSpellOut: true], range: nsRange)
        }

        attributedAccessibilityLabel.append(attributedBundleIdentifier)
        cell.bannerView.accessibilityAttributedLabel = attributedAccessibilityLabel

        return cell
    }

    private func headerText(for section: Section) -> NSAttributedString {
        let account = section.account
        let result = NSMutableAttributedString(string: account.email, attributes: [
            .font: UIFont.preferredFont(forTextStyle: .headline), .foregroundColor: UIColor.label
        ])
        let role = account.isPrimary ? signingText("Primary") : signingText("Additional")
        let detail = "\n\(role) · \(account.id.teamID)"
        result.append(NSAttributedString(string: detail, attributes: [.font: UIFont.preferredFont(forTextStyle: .subheadline)]))
        if sections.count == 1 {
            let text = section.list.free ? NSLocalizedString("""
            Each app and app extension installed with SideStore must register an App ID with Apple. Apple limits non-developer Apple IDs to 10 App IDs at a time.

            **App IDs can't be deleted**, but they do expire after one week. SideStore will automatically renew App IDs for all active apps once they've expired.
            """, comment: "") : NSLocalizedString("""
            Each app and app extension installed with SideStore must register an App ID with Apple.

            App IDs for paid developer accounts never expire, and there is no limit to how many you can create.
            """, comment: "")
            let font = UIFont.preferredFont(forTextStyle: .callout)
            result.append(NSAttributedString(markdownRepresentation: "\n\n" + text, attributes: [.font: font]))
        }
        return result
    }

    private func footerText(for list: SigningAppIDList) -> String {
        switch list.status {
        case .loading: return signingText("Loading App IDs…")
        case .signedOut: return signingText("Sign in again to view App IDs.")
        case .unavailable:
            return list.entries.isEmpty ? signingText("Could not load App IDs.") : signingText("Showing cached App IDs.")
        case .ready:
            let count = list.entries.count
            let label = count == 1 ? NSLocalizedString("1 App ID", comment: "")
                : String(format: NSLocalizedString("%@ App IDs", comment: ""), NSNumber(value: count))
            guard let remaining = list.remaining else { return label }
            return label + " · " + String(format: signingText("%d remaining"), remaining)
        }
    }

    override func collectionView(_ collectionView: UICollectionView, viewForSupplementaryElementOfKind kind: String,
                                 at indexPath: IndexPath) -> UICollectionReusableView {
        let header = kind == UICollectionView.elementKindSectionHeader
        let reusable = collectionView.dequeueReusableSupplementaryView(ofKind: kind, withReuseIdentifier: header ? "Header" : "Footer",
                                                                       for: indexPath) as! TextCollectionReusableView
        let section = sections[indexPath.section]
        if header {
            reusable.layoutMargins.left = view.layoutMargins.left
            reusable.layoutMargins.right = view.layoutMargins.right
            reusable.textLabel.numberOfLines = 0
            reusable.textLabel.attributedText = headerText(for: section)
            reusable.textLabel.accessibilityTraits = .header
        } else {
            reusable.textLabel.text = footerText(for: section.list)
        }
        return reusable
    }
}

extension AppIDsViewController: UICollectionViewDelegateFlowLayout {
    func collectionView(_ collectionView: UICollectionView, layout collectionViewLayout: UICollectionViewLayout,
                        sizeForItemAt indexPath: IndexPath) -> CGSize {
        CGSize(width: collectionView.bounds.width, height: 80)
    }

    func collectionView(_ collectionView: UICollectionView, layout collectionViewLayout: UICollectionViewLayout,
                        referenceSizeForHeaderInSection section: Int) -> CGSize {
        let width = max(1, collectionView.bounds.width - view.layoutMargins.left - view.layoutMargins.right)
        let size = headerText(for: sections[section]).boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        return CGSize(width: collectionView.bounds.width, height: ceil(size.height) + 32)
    }

    func collectionView(_ collectionView: UICollectionView, layout collectionViewLayout: UICollectionViewLayout,
                        referenceSizeForFooterInSection section: Int) -> CGSize {
        CGSize(width: collectionView.bounds.width, height: 50)
    }
}
