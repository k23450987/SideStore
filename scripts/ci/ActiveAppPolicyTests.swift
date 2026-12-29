@main
struct ActiveAppPolicyTests {
    static func main() {
        let free = ActiveAppPolicy(accountLimit: ActiveAppPolicy.freeAccountLimit, ignoresLimit: false)
        precondition(free.limit == 3)
        precondition(free.hasRoom(for: 1, usedSlots: 2))
        precondition(!free.hasRoom(for: 1, usedSlots: 3))
        precondition(!free.hasRoom(for: 2, usedSlots: 2))
        precondition(!free.hasRoom(for: 1, usedSlots: 4))
        let paid = free.forSigningTeam(free: false, enforcesFreeLimit: true)
        precondition(paid.limit == nil && paid.hasRoom(for: 1, usedSlots: 15))
        precondition(paid.forSigningTeam(free: true, enforcesFreeLimit: true).limit == 3)
        precondition(paid.forSigningTeam(free: true, enforcesFreeLimit: false).limit == nil)

        // Both an existing free account and the old cached App ID quota must be ignored.
        for savedLimit in [3, 10, nil] {
            let enabled = ActiveAppPolicy(accountLimit: savedLimit, ignoresLimit: true)
            precondition(enabled.forSigningTeam(free: true, enforcesFreeLimit: true).limit == nil)
            precondition(enabled.limit == nil)
            precondition(enabled.hasRoom(for: 1, usedSlots: 3))
            precondition(enabled.hasRoom(for: 2, usedSlots: 10))

            // A real app may be incorrectly listed as inactive. Never treat SideBackup
            // or an uninstalled app as a live installation.
            precondition(enabled.canReactivateInPlace(appInstalled: true, backupInstalled: false))
            precondition(!enabled.canReactivateInPlace(appInstalled: false, backupInstalled: false))
            precondition(!enabled.canReactivateInPlace(appInstalled: true, backupInstalled: true))
            precondition(!enabled.canReactivateInPlace(appInstalled: false, backupInstalled: true))

            let disabled = ActiveAppPolicy(accountLimit: enabled.accountLimit, ignoresLimit: false)
            precondition(disabled.limit == (savedLimit == nil ? nil : 3))
            precondition(disabled.hasRoom(for: 1, usedSlots: 3) == (savedLimit == nil))
            precondition(!disabled.canReactivateInPlace(appInstalled: true, backupInstalled: false))
        }

        print("Active app policy tests passed")
    }
}
