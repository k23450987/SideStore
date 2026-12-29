/// SideStore's local slot checks are separate from device installation and App ID limits.
struct ActiveAppPolicy {
    static let freeAccountLimit = 3

    let accountLimit: Int?
    let ignoresLimit: Bool

    var limit: Int? {
        guard !ignoresLimit else { return nil }
        // Older versions cached the weekly App ID quota as the active app limit.
        return accountLimit == 10 ? Self.freeAccountLimit : accountLimit
    }

    // A free primary can own apps alongside paid teams and vice versa.
    // The user's override still applies across the entire device.
    func forSigningTeam(free: Bool, enforcesFreeLimit: Bool) -> Self {
        Self(accountLimit: free && enforcesFreeLimit ? Self.freeAccountLimit : nil, ignoresLimit: ignoresLimit)
    }

    func hasRoom(for requiredSlots: Int, usedSlots: Int) -> Bool {
        guard let limit else { return true }
        return requiredSlots <= max(limit - usedSlots, 0)
    }

    // SideBackup can also declare the original app's type while a restore is pending.
    func canReactivateInPlace(appInstalled: Bool, backupInstalled: Bool) -> Bool {
        ignoresLimit && appInstalled && !backupInstalled
    }
}
