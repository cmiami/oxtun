import AppKit
import Observation
import os
import SwiftUI
import OxtunControl
import OxtunKit

/// Owns the long-lived objects and the little bit of cross-window UI state.
@MainActor
@Observable
final class AppModel {
    /// App Intents and the app delegate run outside the SwiftUI environment.
    static let shared = makeShared()

    let store: TunnelStore
    let settings: AppSettings
    let importer: ImportCoordinator
    /// Nil when there is no extension to install (sample data).
    let activator: SystemExtensionActivator?
    let updates = Updates()
    /// Tunnels that were up when a newer extension replaced the running one.
    @ObservationIgnored private var interruptedByReplacement: [UUID] = []

    var selection: UUID?
    var editorRequest: EditorRequest?
    /// Registered by the always-alive menu bar label, so non-view code can open windows.
    @ObservationIgnored var openDashboardAction: (() -> Void)?
    @ObservationIgnored var openSettingsAction: (() -> Void)?
    @ObservationIgnored private var wantsDashboard = false
    @ObservationIgnored private var notifier: Notifier?
    @ObservationIgnored private var policyObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var recentOpens: [URL: Date] = [:]
    /// Serves the `oxtun` command-line tool; the socket work runs off the main thread.
    @ObservationIgnored private var controlServer: ControlSocketServer?

    #if DEBUG
    private(set) var usesSampleData = false

    init(sampleBackend: DemoBackend, managed: Bool = false, allowUserToggle: Bool = true) {
        usesSampleData = true
        activator = nil
        store = TunnelStore(backend: sampleBackend, policySource: SamplePolicySource(managed: managed, allowUserToggle: allowUserToggle))
        // A throwaway domain, so sample runs never touch the real app's settings.
        settings = AppSettings(defaults: UserDefaults(suiteName: "cc.oxtun.Oxtun.demo") ?? .standard)
        importer = ImportCoordinator(store: store)
    }
    #endif

    init() {
        let activator = SystemExtensionActivator()
        let backend = NetworkExtensionBackend()
        backend.extensionWillBeNeeded = { activator.activate() }
        backend.ensureExtensionReady = { try await activator.ensureReady(wait: $0) }
        backend.blockingRequired = { ManagedPolicyReader.policy(from: ManagedPreferencesSource()).requiresBlocking }
        self.activator = activator
        store = TunnelStore(backend: backend, policySource: ManagedPreferencesSource())
        settings = AppSettings()
        importer = ImportCoordinator(store: store)
    }

    func start() {
        settings.applyActivationPolicy()
        store.onPolicyChanged = { [weak self] in self?.policyChanged() }
        // Installing or removing the administrator's profile takes effect without a relaunch. The store also
        // re-reads the policy before every action it guards; these keep what is on screen current.
        for name in [UserDefaults.didChangeNotification, NSApplication.didBecomeActiveNotification] {
            policyObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in await self?.store.refreshPolicy() }
            })
        }
        #if DEBUG
        if usesSampleData {
            // Sample runs exist to be looked at.
            NSApp.setActivationPolicy(.regular)
            Task {
                await store.ensureLoaded()
                openDashboard()
                if CommandLine.arguments.contains("--settings") { openSettings() }
            }
            return
        }
        #endif
        let notifier = Notifier(settings: settings) { [weak self] id in
            self?.selection = id
            self?.openDashboard()
        }
        self.notifier = notifier
        store.onNotice = { notifier.post($0, for: $1) }
        // Replacing the extension after an update stops the running one, and its tunnels with it.
        activator?.willReplace = { [weak self] in
            guard let self else { return }
            await store.ensureLoaded()
            interruptedByReplacement = store.tunnels.filter(\.isOnOrStarting).map(\.id)
        }
        activator?.didReplace = { [weak self] in
            guard let self else { return }
            let interrupted = interruptedByReplacement
            interruptedByReplacement = []
            Task { await self.store.resume(interrupted) }
        }
        activator?.start()
        updates.tunnelActive = { [weak self] in self?.store.tunnels.contains(where: \.isOnOrStarting) ?? false }
        updates.blockingActive = { [weak self] in self?.store.isBlocking ?? false }
        updates.allowedNow = { [weak self] in self?.store.updatesAllowedNow() ?? false }
        updates.apply(allowed: store.policy.allowUpdates, managed: store.policy.isManaged)
        // An administrator's tunnels can arrive and connect on demand at any time, so the extension is installed up front.
        if store.policy.isManaged { activator?.activate() }
        startControlServer()
        Task {
            await store.ensureLoaded()
            // With no tunnels the window is where one gets added.
            if store.tunnels.isEmpty && store.canEditTunnels { openDashboard() }
        }
    }

    private func startControlServer() {
        let log = Logger(subsystem: OxtunIdentifiers.appBundleID, category: "control")
        let path = ControlSocketLocation.defaultSocketPath
        let server = ControlSocketServer(socketPath: path) { [store] in await store.handle($0) }
        do {
            try server.start()
            controlServer = server
            log.info("control server listening at \(path, privacy: .public)")
        } catch {
            log.error("control server could not listen at \(path, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    private func policyChanged() {
        if activator != nil { updates.apply(allowed: store.policy.allowUpdates, managed: store.policy.isManaged) }
        if store.policy.isManaged { activator?.activate() }
        // An editor left open would let a now-managed user save.
        if !store.canEditTunnels { editorRequest = nil }
    }

    func openDashboard() {
        guard let action = openDashboardAction else {
            // Launch-time requests arrive before the menu bar label exists.
            wantsDashboard = true
            return
        }
        action()
        NSApp.activate()
    }

    func registerWindowActions(openDashboard: @escaping () -> Void, openSettings: @escaping () -> Void) {
        openDashboardAction = openDashboard
        openSettingsAction = openSettings
        if wantsDashboard {
            wantsDashboard = false
            self.openDashboard()
        }
    }

    func openSettings() {
        openSettingsAction?()
        NSApp.activate()
    }

    func edit(_ tunnel: Tunnel) {
        guard store.canModify(tunnel) else { return }
        selection = tunnel.id
        editorRequest = EditorRequest(tunnelID: tunnel.id, name: tunnel.name, wgQuick: tunnel.wgQuick, preferences: tunnel.preferences)
        openDashboard()
    }

    func newEmptyTunnel() {
        guard store.canEditTunnels else { return }
        editorRequest = EditorRequest(tunnelID: nil, name: store.uniqueName(String(localized: "New Tunnel", comment: "Title of the tunnel editor for a new tunnel, and the name such a tunnel starts with.")),
                                      wgQuick: ImportCoordinator.emptyTunnelText(), preferences: TunnelPreferences())
        openDashboard()
    }

    func open(_ urls: [URL]) {
        // AppKit and SwiftUI can both deliver the same open event; import each file once.
        let now = Date()
        recentOpens = recentOpens.filter { now.timeIntervalSince($0.value) < 2 }
        let fresh = urls.filter { recentOpens[$0] == nil }
        for url in fresh { recentOpens[url] = now }
        guard !fresh.isEmpty else { return }
        // Errors and the new tunnel are shown in the dashboard.
        openDashboard()
        importer.open(fresh)
    }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

extension AppModel {
    private static func makeShared() -> AppModel {
        #if DEBUG
        if CommandLine.arguments.contains("--demo") {
            return AppModel(sampleBackend: DemoBackend(managed: CommandLine.arguments.contains("--managed")),
                            managed: CommandLine.arguments.contains("--managed"),
                            allowUserToggle: !CommandLine.arguments.contains("--no-toggle"))
        }
        #endif
        return AppModel()
    }
}

#if DEBUG
/// Sample data for previews, review and screenshots. None of this is compiled into the product.
struct SamplePolicySource: ManagedPreferenceSource {
    var managed: Bool
    var allowUserToggle: Bool

    func forcedValue(forKey key: String) -> ForcedPreference {
        switch key {
        case ManagedPolicyKey.managed: managed ? .bool(true) : .notForced
        case ManagedPolicyKey.allowUserToggle: allowUserToggle ? .notForced : .bool(false)
        default: .notForced
        }
    }
}

extension AppModel {
    static func preview() -> AppModel {
        let model = AppModel(sampleBackend: DemoBackend())
        Task { await model.store.ensureLoaded() }
        return model
    }
}
#endif
