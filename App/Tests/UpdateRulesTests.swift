import Foundation
import Testing
@testable import OxtunAppCore

@Suite struct UpdateRulesTests {
    private let on = UpdateSettings(checksAutomatically: true, installsAutomatically: true)
    private let userChoice = UpdateSettings(checksAutomatically: true, installsAutomatically: false)

    @Test func modeFollowsPolicy() {
        #expect(UpdateRules.mode(allowed: true, managed: false) == .user)
        #expect(UpdateRules.mode(allowed: true, managed: true) == .managed)
        #expect(UpdateRules.mode(allowed: false, managed: true) == .off)
        #expect(UpdateRules.mode(allowed: false, managed: false) == .off)
    }

    // An update found in the background with no window open: no Sparkle window, an item in the menu instead.
    @Test func backgroundUpdateWithNoWindowBecomesAMenuItem() {
        #expect(!UpdateRules.showsWindowForScheduledUpdate(mode: .user, hasOpenWindow: false))
        #expect(UpdateRules.offersWaitingUpdate(mode: .user, shownInWindow: false))
    }

    @Test func backgroundUpdateWithAWindowOpenUsesSparklesWindow() {
        #expect(UpdateRules.showsWindowForScheduledUpdate(mode: .user, hasOpenWindow: true))
        #expect(!UpdateRules.offersWaitingUpdate(mode: .user, shownInWindow: true))
    }

    @Test func managedUserIsShownNothing() {
        #expect(!UpdateRules.showsWindowForScheduledUpdate(mode: .managed, hasOpenWindow: true))
        #expect(!UpdateRules.offersWaitingUpdate(mode: .managed, shownInWindow: false))
    }

    // An app installed from a package belongs to root, so a standard user cannot replace it.
    @Test func rootOwnedAppNeedsAnAdministrator() {
        #expect(!UpdateRules.installsWithoutAdministrator(owner: 0, user: 501, bundleWritable: false, folderWritable: false))
        // An administrator can write to /Applications, but still does not own the bundle.
        #expect(!UpdateRules.installsWithoutAdministrator(owner: 0, user: 501, bundleWritable: false, folderWritable: true))
        #expect(!UpdateRules.installsWithoutAdministrator(owner: 501, user: 501, bundleWritable: true, folderWritable: false))
        #expect(!UpdateRules.installsWithoutAdministrator(owner: nil, user: 501, bundleWritable: true, folderWritable: true))
        #expect(UpdateRules.installsWithoutAdministrator(owner: 501, user: 501, bundleWritable: true, folderWritable: true))
    }

    @Test func onlyAManagedUpdateIsLeftToTheAdministrator() {
        #expect(UpdateRules.leavesUpdateToAdministrator(mode: .managed, installsWithoutAdministrator: false))
        #expect(!UpdateRules.leavesUpdateToAdministrator(mode: .managed, installsWithoutAdministrator: true))
        // A user who controls updates gets Sparkle's ordinary password prompt.
        #expect(!UpdateRules.leavesUpdateToAdministrator(mode: .user, installsWithoutAdministrator: false))
    }

    @Test func managementSetsTheUsersSettingsAsideAndRestoresThem() {
        let entered = UpdateRules.settings(entering: .managed, current: userChoice, setAside: nil)
        #expect(entered.settings == on)
        #expect(entered.setAside == userChoice)
        // A second launch while managed must not mistake the forced values for the user's.
        let again = UpdateRules.settings(entering: .managed, current: on, setAside: entered.setAside)
        #expect(again.setAside == userChoice)
        let left = UpdateRules.settings(entering: .user, current: on, setAside: again.setAside)
        #expect(left.settings == userChoice)
        #expect(left.setAside == nil)
    }

    // An administrator who later turns updates off, then removes the profile: the user's choice still comes back.
    @Test func settingsComeBackAfterUpdatesWereOffWhileManaged() {
        let entered = UpdateRules.settings(entering: .managed, current: userChoice, setAside: nil)
        let off = UpdateRules.settings(entering: .off, current: entered.settings, setAside: entered.setAside)
        #expect(off.settings == on)
        #expect(off.setAside == userChoice)
        let left = UpdateRules.settings(entering: .user, current: off.settings, setAside: off.setAside)
        #expect(left.settings == userChoice)
        #expect(left.setAside == nil)
    }

    @Test func withoutManagementSettingsAreLeftAlone() {
        let result = UpdateRules.settings(entering: .user, current: userChoice, setAside: nil)
        #expect(result.settings == userChoice)
        #expect(result.setAside == nil)
    }

    @Test func installWaitsWhileATunnelIsUp() {
        let now = Date()
        #expect(!UpdateRules.installsNow(mode: .managed, tunnelActive: true, hasOpenWindow: false, pendingSince: now, now: now))
        #expect(!UpdateRules.installsNow(mode: .user, tunnelActive: true, hasOpenWindow: false, pendingSince: now, now: now))
        #expect(UpdateRules.installsNow(mode: .managed, tunnelActive: false, hasOpenWindow: true, pendingSince: now, now: now))
        #expect(UpdateRules.installsNow(mode: .user, tunnelActive: false, hasOpenWindow: false, pendingSince: now, now: now))
    }

    @Test func aUsersOpenWindowIsNotInterrupted() {
        let now = Date()
        #expect(!UpdateRules.installsNow(mode: .user, tunnelActive: false, hasOpenWindow: true, pendingSince: now, now: now))
    }

    @Test func aUsersBlockingTunnelIsNeverDroppedUnasked() {
        let since = Date()
        let after = since.addingTimeInterval(UpdateRules.longestDeferral)
        #expect(!UpdateRules.installsNow(mode: .user, tunnelActive: true, blocking: true, hasOpenWindow: false, pendingSince: since, now: after))
        #expect(UpdateRules.installsNow(mode: .managed, tunnelActive: true, blocking: true, hasOpenWindow: false, pendingSince: since, now: after))
    }

    @Test func installHappensAnywayAfterTheLongestDeferral() {
        let since = Date()
        let justBefore = since.addingTimeInterval(UpdateRules.longestDeferral - 1)
        let after = since.addingTimeInterval(UpdateRules.longestDeferral)
        #expect(!UpdateRules.installsNow(mode: .managed, tunnelActive: true, hasOpenWindow: false, pendingSince: since, now: justBefore))
        #expect(UpdateRules.installsNow(mode: .managed, tunnelActive: true, hasOpenWindow: false, pendingSince: since, now: after))
        #expect(UpdateRules.installsNow(mode: .user, tunnelActive: true, hasOpenWindow: true, pendingSince: since, now: after))
    }
}
