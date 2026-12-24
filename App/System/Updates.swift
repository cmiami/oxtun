import AppKit
import Observation
import os
import Sparkle

/// Application updates, by Sparkle 2 with its standard windows. The feed is Info.plist's
/// `SUFeedURL`; the feed and every download are signed with EdDSA and checked against
/// `SUPublicEDKey` before anything is extracted. No system profile is sent. For a download whose
/// EdDSA signature does not verify (after the update key changes, say), Sparkle falls back to
/// accepting it only if it is signed with a Developer ID of the same team as the running app.
///
/// With automatic checks on, the app checks once at every launch and Sparkle again 24 hours
/// after its last check. An update found by a check the user did not ask for shows in Sparkle's
/// window while one of the app's windows is open, and otherwise only as an item in the menu bar
/// menu: an app that lives in the menu bar never puts a window in front of the user's work.
///
/// An update that is downloaded and installed automatically waits for a moment when no tunnel is
/// up, because installing relaunches the app and can replace the extension (see `UpdateRules.installsNow`).
/// Quitting installs it too, so at the latest it is in place at the next launch.
///
/// On a managed Mac the user is never asked anything. An update that can be installed without
/// an administrator is downloaded and installed that way, with no window; one that cannot is left
/// for the administrator. The policy can also turn updates off altogether; it is read again before
/// an update goes ahead and before one is installed, since Sparkle acts on its own schedule.
@MainActor
@Observable
final class Updates: NSObject {
    @ObservationIgnored private var controller: SPUStandardUpdaterController?
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []

    private(set) var mode = UpdateMode.off
    /// Whether the user controls updates. False hides every update control.
    var isAvailable: Bool { mode == .user }
    /// A managed Mac found an update that needs an administrator to install.
    private(set) var awaitsAdministrator = false
    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "", category: "updates")
    /// False while a check or an update is already under way.
    private(set) var canCheck = false
    private(set) var automaticallyChecks = false
    private(set) var automaticallyInstalls = false
    /// Sparkle holds an update it found while no window was open, until the user attends to it.
    private(set) var reminding = false
    /// An update is downloaded and waits for a moment when no tunnel is up.
    var installPending: Bool { pendingInstall != nil }

    /// Follows the policy: starts the updater when updates are allowed, and lets go of it when they are not.
    func apply(allowed: Bool, managed: Bool) {
        var wanted = UpdateRules.mode(allowed: allowed, managed: managed)
        #if DEBUG
        // Debug builds carry no update key; they update only from a feed named for a test.
        if Self.testFeed == nil { wanted = .off } else if Self.testManaged, wanted == .user { wanted = .managed }
        #endif
        guard wanted != mode else { return }
        mode = wanted
        awaitsAdministrator = false
        guard wanted != .off else {
            observations = []
            installTimer?.invalidate()
            installTimer = nil
            pendingInstall = nil
            controller = nil
            canCheck = false
            reminding = false
            return
        }
        let starting = controller == nil
        let controller = self.controller ?? makeController()
        let updater = controller.updater
        // The administrator's choice replaces the user's settings, which come back when management ends.
        let defaults = UserDefaults.standard
        let current = UpdateSettings(checksAutomatically: updater.automaticallyChecksForUpdates,
                                     installsAutomatically: updater.automaticallyDownloadsUpdates)
        let saved = (defaults.array(forKey: Self.userChoiceKey) as? [Bool]).flatMap {
            $0.count == 2 ? UpdateSettings(checksAutomatically: $0[0], installsAutomatically: $0[1]) : nil
        }
        let result = UpdateRules.settings(entering: wanted, current: current, setAside: saved)
        if result.settings != current {
            updater.automaticallyChecksForUpdates = result.settings.checksAutomatically
            updater.automaticallyDownloadsUpdates = result.settings.installsAutomatically
        }
        if let setAside = result.setAside {
            defaults.set([setAside.checksAutomatically, setAside.installsAutomatically], forKey: Self.userChoiceKey)
        } else {
            defaults.removeObject(forKey: Self.userChoiceKey)
        }
        if wanted == .managed { reminding = false }
        if starting { start(controller) }
    }

    /// The user's two update settings, set aside while the Mac is managed.
    private static let userChoiceKey = "UpdateSettingsBeforeManagement"

    /// Made without starting, so the settings are in place before the first check.
    private func makeController() -> SPUStandardUpdaterController {
        let controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: self)
        self.controller = controller
        let updater = controller.updater
        // Sparkle changes these itself too: its update window has a checkbox for installing automatically.
        observations = [
            updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] updater, _ in
                MainActor.assumeIsolated { self?.canCheck = updater.canCheckForUpdates }
            },
            updater.observe(\.automaticallyChecksForUpdates, options: [.initial, .new]) { [weak self] updater, _ in
                MainActor.assumeIsolated { self?.automaticallyChecks = updater.automaticallyChecksForUpdates }
            },
            updater.observe(\.automaticallyDownloadsUpdates, options: [.initial, .new]) { [weak self] updater, _ in
                MainActor.assumeIsolated { self?.automaticallyInstalls = updater.automaticallyDownloadsUpdates }
            },
        ]
        return controller
    }

    private func start(_ controller: SPUStandardUpdaterController) {
        controller.startUpdater()
        // Sparkle's own schedule only fires 24 hours after the last check; this checks at every launch.
        // It has to be asked before Sparkle's own start-up work begins on the next turn of the run loop.
        if controller.updater.automaticallyChecksForUpdates { controller.updater.checkForUpdatesInBackground() }
    }

    /// Whether this user can replace the app where it is installed. Sparkle asks for an
    /// administrator's password otherwise: an app installed from a package belongs to root.
    private static var installsWithoutAdministrator: Bool {
        let bundle = Bundle.main.bundleURL
        let owner = (try? FileManager.default.attributesOfItem(atPath: bundle.path))?[.ownerAccountID] as? NSNumber
        return UpdateRules.installsWithoutAdministrator(
            owner: owner?.uint32Value, user: getuid(),
            bundleWritable: FileManager.default.isWritableFile(atPath: bundle.path),
            folderWritable: FileManager.default.isWritableFile(atPath: bundle.deletingLastPathComponent().path))
    }

    // MARK: Installing at a quiet moment

    /// Whether a tunnel is up or coming up. Installing relaunches the app and can replace the
    /// extension, which leaves an always-on tunnel's traffic unprotected for a moment.
    @ObservationIgnored var tunnelActive: () -> Bool = { false }
    /// Whether such a tunnel blocks connections outside it.
    @ObservationIgnored var blockingActive: () -> Bool = { false }
    /// Whether the policy, read now, allows updates.
    @ObservationIgnored var allowedNow: () -> Bool = { false }
    /// An update Sparkle has downloaded and prepared; `install` installs it and relaunches.
    private var pendingInstall: (version: String, since: Date, install: () -> Void)?
    @ObservationIgnored private var installTimer: Timer?

    private func installWhenQuiet() {
        guard let pending = pendingInstall else { return }
        guard UpdateRules.installsNow(mode: mode, tunnelActive: tunnelActive(), blocking: blockingActive(), hasOpenWindow: hasOpenWindow,
                                      pendingSince: pending.since, now: Date()) else {
            // Looked at again shortly; only while an update is waiting.
            if installTimer == nil {
                installTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { self?.installWhenQuiet() }
                }
            }
            return
        }
        installNow()
    }

    /// Installs the waiting update and relaunches, whatever is connected: the user asked for it,
    /// or the quiet moment has come.
    func installNow() {
        guard let pending = pendingInstall, allowedNow() else { return }
        installTimer?.invalidate()
        installTimer = nil
        pendingInstall = nil
        Self.log.notice("installing update \(pending.version, privacy: .public)")
        pending.install()
    }

    /// "Check for Updates…": Sparkle's window reports the result. While an update is waiting
    /// in the menu bar menu, this brings that update's window forward instead.
    func check() {
        // The app has no Dock icon to bring Sparkle's window forward otherwise.
        NSApp.activate()
        controller?.checkForUpdates(nil)
    }

    func setAutomaticallyChecks(_ on: Bool) {
        controller?.updater.automaticallyChecksForUpdates = on
    }

    func setAutomaticallyInstalls(_ on: Bool) {
        controller?.updater.automaticallyDownloadsUpdates = on
    }

    /// Whether one of the app's own windows is open, where an update may be shown unasked.
    private var hasOpenWindow: Bool {
        NSApp.windows.contains { $0.isVisible && $0.styleMask.contains(.titled) && !$0.isMiniaturized }
    }

    #if DEBUG
    /// Debug builds only: a local copy of the feed, for testing an update end to end.
    private static var testFeed: String? { ProcessInfo.processInfo.environment["OXTUN_UPDATE_FEED"] }
    /// Debug builds only: behave as on a managed Mac, which a test cannot otherwise arrange.
    private static var testManaged: Bool { ProcessInfo.processInfo.environment["OXTUN_UPDATE_MANAGED"] != nil }
    #endif
}

extension Updates: SPUUpdaterDelegate {
    #if DEBUG
    func feedURLString(for updater: SPUUpdater) -> String? { Self.testFeed }
    #endif

    func updater(_ updater: SPUUpdater, shouldProceedWithUpdate updateItem: SUAppcastItem, updateCheck: SPUUpdateCheck) throws {
        guard allowedNow() else { throw CocoaError(.userCancelled) }
        guard UpdateRules.leavesUpdateToAdministrator(mode: mode, installsWithoutAdministrator: Self.installsWithoutAdministrator) else { return }
        // Going on would end in a password prompt the managed user cannot answer.
        awaitsAdministrator = true
        Self.log.notice("update \(updateItem.versionString, privacy: .public) left for the administrator: this user cannot replace the app")
        throw CocoaError(.fileWriteNoPermission)
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        // Nothing is shown for a background check that fails; the log is where it can be found.
        if let error = error as NSError?, error.code != Int(SUError.noUpdateError.rawValue), !awaitsAdministrator {
            Self.log.notice("update check ended: \(error.localizedDescription, privacy: .public)")
        }
    }

    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem, immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        // An update downloaded automatically. The app stays in the menu bar for weeks, so "on quit"
        // would mean never: it is installed at the first quiet moment instead. Quitting installs it too.
        pendingInstall = (item.versionString, pendingInstall?.since ?? Date(), immediateInstallHandler)
        installWhenQuiet()
        return true
    }
}

extension Updates: @preconcurrency SPUStandardUserDriverDelegate {
    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool {
        UpdateRules.showsWindowForScheduledUpdate(mode: mode, hasOpenWindow: hasOpenWindow)
    }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        reminding = UpdateRules.offersWaitingUpdate(mode: mode, shownInWindow: handleShowingUpdate)
        guard handleShowingUpdate else { return }
        if !state.userInitiated { NSApp.activate() }
    }

    func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        reminding = false
    }

    func standardUserDriverWillFinishUpdateSession() {
        reminding = false
    }
}
