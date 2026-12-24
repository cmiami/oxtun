import Foundation

/// Who decides about updates.
enum UpdateMode: Equatable {
    case off
    /// The user decides: settings, "Check for Updates…", Sparkle's windows.
    case user
    /// Checks and installs by itself, and shows nothing the user could act on.
    case managed
}

/// The user's two update settings.
struct UpdateSettings: Equatable {
    var checksAutomatically: Bool
    var installsAutomatically: Bool
}

/// The decisions the updater makes, apart from the updater itself, so they can be tested.
enum UpdateRules {
    static func mode(allowed: Bool, managed: Bool) -> UpdateMode {
        !allowed ? .off : managed ? .managed : .user
    }

    /// Whether an update found by a check nobody asked for may open Sparkle's window. Otherwise
    /// it waits as an item in the menu bar menu: nothing is put in front of the user's work.
    static func showsWindowForScheduledUpdate(mode: UpdateMode, hasOpenWindow: Bool) -> Bool {
        mode == .user && hasOpenWindow
    }

    /// Whether the menu bar menu offers the waiting update. A managed user is offered nothing.
    static func offersWaitingUpdate(mode: UpdateMode, shownInWindow: Bool) -> Bool {
        mode == .user && !shownInWindow
    }

    /// Whether this user can replace the app where it is installed. Sparkle asks for an
    /// administrator's password otherwise: an app installed from a package belongs to root.
    static func installsWithoutAdministrator(owner: uid_t?, user: uid_t, bundleWritable: Bool, folderWritable: Bool) -> Bool {
        owner == user && bundleWritable && folderWritable
    }

    /// A managed user is never shown a password prompt; such an update is the administrator's to install.
    static func leavesUpdateToAdministrator(mode: UpdateMode, installsWithoutAdministrator: Bool) -> Bool {
        mode == .managed && !installsWithoutAdministrator
    }

    /// Entering managed mode sets the user's settings aside and turns both on; leaving it restores them.
    static func settings(entering mode: UpdateMode, current: UpdateSettings, setAside: UpdateSettings?)
        -> (settings: UpdateSettings, setAside: UpdateSettings?) {
        switch mode {
        case .managed: (UpdateSettings(checksAutomatically: true, installsAutomatically: true), setAside ?? current)
        case .user: (setAside ?? current, nil)
        case .off: (current, setAside)
        }
    }

    /// How long a downloaded update waits for a quiet moment before it is installed regardless.
    /// Long enough to cover a working week of an always-on tunnel, short enough that a
    /// security fix is not put off indefinitely.
    static let longestDeferral: TimeInterval = 7 * 24 * 60 * 60

    /// Whether an update that was downloaded automatically is installed now, which relaunches the app
    /// and, when the extension changed, drops connected tunnels for a moment. It waits while a tunnel
    /// is up, and while a user who controls updates has a window open.
    ///
    /// A user's tunnel that blocks connections outside it is never dropped unasked, not even then: the
    /// Mac would be unprotected for that moment. The menu bar menu offers the update meanwhile. A managed
    /// user is offered nothing, so there the deadline stands.
    static func installsNow(mode: UpdateMode, tunnelActive: Bool, blocking: Bool = false, hasOpenWindow: Bool, pendingSince: Date, now: Date) -> Bool {
        if blocking, mode == .user { return false }
        if now.timeIntervalSince(pendingSince) >= longestDeferral { return true }
        if tunnelActive { return false }
        return mode == .managed || !hasOpenWindow
    }
}
