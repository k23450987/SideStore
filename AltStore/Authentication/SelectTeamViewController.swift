//
//  SelectTeamViewController.swift
//  AltStore
//
//  Created by Megarushing on 4/26/21.
//  Copyright © 2021 Riley Testut. All rights reserved.
//

@preconcurrency import UIKit
import SideSign

final class SelectTeamViewController: UITableViewController
{
    public var teams: [ALTTeam]?
    public var completionHandler: ((Result<ALTTeam, Swift.Error>)  -> Void)?
    
    override func viewDidLoad() {
        super.viewDidLoad()
        // Returning to the credentials form would leave resolveTeam waiting.
        navigationItem.hidesBackButton = true
        navigationItem.rightBarButtonItem = UIBarButtonItem(barButtonSystemItem: .cancel, target: self, action: #selector(cancel))
    }
    
    #if !os(tvOS)
    override var preferredStatusBarStyle: UIStatusBarStyle {
        return .lightContent
    }
    #endif
    
    override func numberOfSections(in tableView: UITableView) -> Int {
        return 1
    }
    
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        return teams?.count ?? 0
    }
    
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        guard let teams, teams.indices.contains(indexPath.row) else { return }
        finish(.success(teams[indexPath.row]))
    }

    @objc private func cancel() {
        finish(.failure(CancellationError()))
    }

    private func finish(_ result: Result<ALTTeam, Swift.Error>) {
        // Provisioning can take several seconds with the picker still on screen.
        // A second tap must not resume the same checked continuation.
        guard let completionHandler else { return }
        self.completionHandler = nil
        tableView.allowsSelection = false
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.startAnimating()
        navigationItem.rightBarButtonItem = UIBarButtonItem(customView: spinner)
        completionHandler(result)
    }
    
    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "TeamCell", for: indexPath) as! InsetGroupTableViewCell

        if let team = teams?[indexPath.row] {
            cell.textLabel?.text = team.name
            cell.detailTextLabel?.text = [team.type.displayName, team.identifier].joined(separator: " · ")
        }
        if indexPath.row == 0
        {
            cell.style = InsetGroupTableViewCell.Style.top
        } else if indexPath.row == self.tableView(self.tableView, numberOfRowsInSection: indexPath.section) - 1 {
            cell.style = InsetGroupTableViewCell.Style.bottom
        } else {
            cell.style = InsetGroupTableViewCell.Style.middle
        }

        return cell
    }
    
    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        "Teams"
    }
    
}
