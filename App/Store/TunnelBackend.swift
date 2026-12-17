import Foundation
import OxtunKit

/// One stored tunnel as the backend sees it. Only Sendable values cross this
/// boundary so the store can run against NetworkExtension or an in-memory fake.
struct BackendTunnel: Sendable, Equatable, Identifiable {
    var id: UUID
    var name: String
    var wgQuick: String
    var preferences: TunnelPreferences
    var state: TunnelSummary.State
    /// Installed by a configuration profile: the app can start and stop it but never changes or removes it.
    var isProfileInstalled = false
}

/// Errors whose description was written for the user: what happened, then what to do.
/// Anything else is logged and replaced with a plain line by `TunnelStore`.
protocol UserFacingError: LocalizedError {}

enum BackendError: UserFacingError {
    case tunnelNotFound
    case notRunning
    case timedOut
    case managed
    case configurationUnreadable
    case handOverFailed
    case invalidManagedConfiguration
    case message(String)

    var errorDescription: String? {
        switch self {
        case .tunnelNotFound: String(localized: "That tunnel was removed.")
        case .handOverFailed: String(localized: "Couldn\u{2019}t turn on automatic connection for this tunnel. Connect it once, then save it again.")
        case .notRunning: String(localized: "Connect the tunnel first.")
        case .timedOut: String(localized: "The tunnel is not responding. Disconnect it and connect again.")
        case .managed: String(localized: "This Mac\u{2019}s tunnels are managed by your organization.")
        case .configurationUnreadable: String(localized: "Couldn\u{2019}t read this tunnel from your Keychain. Unlock the Keychain and try again.")
        case .invalidManagedConfiguration: String(localized: "This tunnel\u{2019}s configuration is invalid. Contact your administrator.")
        case .message(let text): text
        }
    }
}

@MainActor
protocol TunnelBackend: AnyObject {
    /// Called when a tunnel's connection state changes.
    var onStateChange: ((UUID, TunnelSummary.State) -> Void)? { get set }
    /// Called when the set of configurations changed outside the app (System Settings).
    var onConfigurationsChanged: (() -> Void)? { get set }

    func loadAll() async throws -> [BackendTunnel]
    /// Creates or updates. Does not change the connection state.
    func save(id: UUID, name: String, wgQuick: String, preferences: TunnelPreferences) async throws
    func remove(id: UUID) async throws
    /// Returns once a tunnel can be started. With `waitForSetup` false, fails at once if that needs
    /// the user to approve something first; with it true, waits however long the user takes.
    func prepareToStart(waitForSetup: Bool) async throws
    func start(id: UUID) async throws
    /// Gives the extension the current configuration of a stopped tunnel without connecting it, then
    /// sets on-demand as the tunnel's preferences say. On failure on-demand stays off.
    func handOver(id: UUID, waitForSetup: Bool) async throws
    func stop(id: UUID) async throws
    /// Stops the user's own tunnels and keeps them from starting, without removing them.
    func suspendUserTunnels() async
    func send(_ request: ProviderRequest, to id: UUID) async throws -> ProviderResponse
    /// Why the tunnel's last start ended without connecting, in the extension's words (English, redacted). Nil if not known.
    func startFailure(id: UUID) async -> String?
}
