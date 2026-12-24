import Accessibility
import Foundation
import NetworkExtension
import Observation
import os
import OxtunKit

/// Queue behind the current utterance, without moving focus.
func announce(_ message: String) {
    var speech = AttributedString(message)
    speech.accessibilitySpeechAnnouncementPriority = .low
    AccessibilityNotification.Announcement(speech).post()
}

/// Source of truth for the UI, App Intents and the CLI control server.
@MainActor
@Observable
final class TunnelStore {
    private(set) var tunnels: [Tunnel] = []
    private(set) var hasLoaded = false
    /// Set by an administrator's profile; `.standalone` when the user owns their tunnels.
    private(set) var policy: ManagedPolicy = .standalone
    private(set) var loadError: String?

    @ObservationIgnored let backend: any TunnelBackend
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    /// Windows and popovers currently on screen; decides the polling interval.
    @ObservationIgnored private var visibleSurfaces = 0
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var liveData: [UUID: TunnelLive] = [:]
    @ObservationIgnored private let policySource: any ManagedPreferenceSource
    /// Called after the policy changed and the tunnel list was reloaded for it.
    @ObservationIgnored var onPolicyChanged: (() -> Void)?
    /// Called when a tunnel stops working, works again or fails.
    @ObservationIgnored var onNotice: ((TunnelNotice, Tunnel) -> Void)?

    /// 15 minutes at one sample a second; bounds memory per tunnel.
    static let historyLength = 900

    /// The policy is read before anything can reach the store, so nothing is ever served under the wrong one.
    init(backend: any TunnelBackend, policySource: any ManagedPreferenceSource) {
        self.backend = backend
        self.policySource = policySource
        policy = ManagedPolicyReader.policy(from: policySource)
        backend.onStateChange = { [weak self] id, state in self?.apply(state: state, to: id) }
        backend.onConfigurationsChanged = { [weak self] in Task { await self?.reload() } }
    }

    // MARK: Policy

    /// Adding, changing and removing tunnels is the administrator's job on a managed Mac.
    var canEditTunnels: Bool { !policy.isManaged }
    var canToggle: Bool { !policy.isManaged || policy.allowUserToggle }

    /// Whether this tunnel is set to block connections outside it, by the user, a profile or the policy.
    func blocksOutside(_ tunnel: Tunnel) -> Bool {
        tunnel.preferences.blockOutsideTunnel || (policy.requiresBlocking && !tunnel.isProfileInstalled)
    }

    /// Whether a tunnel that is up or coming up blocks connections outside it.
    var isBlocking: Bool { tunnels.contains { $0.isOnOrStarting && blocksOutside($0) } }

    /// Whether this tunnel's configuration may be shown, changed or removed here.
    func canModify(_ tunnel: Tunnel) -> Bool { canEditTunnels && !tunnel.isProfileInstalled }

    /// Reads the policy again. Cheap, and done before every action that the policy could forbid,
    /// because a profile can be installed while the app sits in the menu bar.
    func refreshPolicy() async {
        let current = ManagedPolicyReader.policy(from: policySource)
        guard current != policy else { return }
        policy = current
        // Which tunnels are shown depends on the policy. The user's own go at once, not after the reload.
        if current.isManaged { tunnels.removeAll { !$0.isProfileInstalled } }
        if hasLoaded { await reload() }
        onPolicyChanged?()
    }

    /// For work that cannot wait for `refreshPolicy` (an update Sparkle found on its own): the policy read now.
    /// A change is taken up as well.
    func updatesAllowedNow() -> Bool {
        let current = ManagedPolicyReader.policy(from: policySource)
        if current != policy { Task { await refreshPolicy() } }
        return current.allowUpdates
    }

    // MARK: Derived

    var summaries: [TunnelSummary] { tunnels.map(summary) }

    func summary(_ tunnel: Tunnel) -> TunnelSummary {
        let state = tunnel.config == nil ? .invalid : tunnel.state
        let runtime = tunnel.isUp ? live(tunnel.id).runtime : nil
        let handshake = tunnel.isUp && live(tunnel.id).hasCompletedHandshake
        let lastError = tunnel.lastError ?? tunnel.startFailure
        guard canModify(tunnel) else {
            // Nothing from an administrator's configuration leaves the store: not keys, endpoints, how many peers
            // there are (the runtime is stripped as it arrives, see `record`), or the reason a start failed,
            // which can name any of them.
            return TunnelSummary(id: tunnel.id, name: tunnel.name, state: state, onDemand: tunnel.preferences.onDemand, runtime: runtime,
                                 lastError: lastError == nil ? nil : Self.administratorMessage, hasCompletedHandshake: handshake,
                                 blocksOutsideTunnel: blocksOutside(tunnel))
        }
        return TunnelSummary(id: tunnel.id, name: tunnel.name, state: state,
                             addresses: tunnel.config?.interface.addresses ?? [], routes: tunnel.routes,
                             onDemand: tunnel.preferences.onDemand, runtime: runtime, lastError: lastError,
                             hasCompletedHandshake: handshake, blocksOutsideTunnel: blocksOutside(tunnel))
    }

    /// The only reason given for an administrator's tunnel. Command-line output, so English.
    static let administratorMessage = "This tunnel is managed by your organization. Contact your administrator."

    /// Per-second data for one tunnel. Read it in the view that displays it, not in a parent.
    func live(_ id: UUID) -> TunnelLive {
        if let existing = liveData[id] { return existing }
        let created = TunnelLive()
        liveData[id] = created
        return created
    }

    var aggregate: AggregateState {
        let active = tunnels.filter { $0.isUp || $0.state == .connecting }
        if active.isEmpty { return .off }
        if active.contains(where: { $0.health == .degraded || $0.health == .error }) { return .degraded }
        if active.contains(where: { $0.health == .connecting }) { return .connecting }
        return .healthy
    }

    /// Tunnels by group, ungrouped first, groups alphabetical.
    var grouped: [(group: String?, tunnels: [Tunnel])] {
        let buckets = Dictionary(grouping: tunnels) { tunnel -> String in
            tunnel.preferences.group?.trimmingCharacters(in: .whitespaces) ?? ""
        }
        return buckets.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.map { key in
            (group: key.isEmpty ? nil : key, tunnels: buckets[key] ?? [])
        }
    }

    func tunnel(_ id: UUID?) -> Tunnel? {
        guard let id else { return nil }
        return tunnels.first { $0.id == id }
    }

    /// Resolves a CLI or Shortcuts reference: UUID string first, then exact name, then case-insensitive name.
    func tunnel(matching reference: String) -> Tunnel? {
        if let id = UUID(uuidString: reference), let match = tunnel(id) { return match }
        return tunnels.first { $0.name == reference }
            ?? tunnels.first { $0.name.compare(reference, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }
    }

    func uniqueName(_ base: String, excluding id: UUID? = nil) -> String {
        let taken = Set(tunnels.filter { $0.id != id }.map { $0.name.lowercased() })
        // Names from files and other tunnels are made valid here instead of failing the import.
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = String(localized: "Tunnel", comment: "Shortcuts app: the name of the tunnel type and of the tunnel parameter. Also the name of a tunnel that has none.")
        let root = trimmed.isEmpty ? fallback : TunnelConfig.sanitizedName(trimmed)
        guard taken.contains(root.lowercased()) else { return root }
        var index = 2
        while true {
            // Leave room for the number within the length limit.
            let suffix = " \(index)"
            let candidate = String(root.prefix(TunnelConfig.maximumNameLength - suffix.count)).trimmingCharacters(in: .whitespaces) + suffix
            if !taken.contains(candidate.lowercased()) { return candidate }
            index += 1
        }
    }

    // MARK: Loading

    /// Intents and the control server may arrive before the first load finishes.
    func ensureLoaded() async {
        if hasLoaded { return }
        let task = loadTask ?? Task { await self.reload() }
        loadTask = task
        await task.value
        loadTask = nil
    }

    func reload() async {
        do {
            let records = try await backend.loadAll()
            if policy.isManaged {
                // The user's own tunnels are kept but must not run while an administrator manages this Mac.
                // Done on every reload, so one turned back on in System Settings, or left on by a failed save, is caught.
                await backend.suspendUserTunnels()
            }
            // The policy as it is now, not as it was before the waits above.
            var seen: Set<UUID> = []
            let loaded = records.filter { (!policy.isManaged || $0.isProfileInstalled) && seen.insert($0.id).inserted }
            let previous = Dictionary(tunnels.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            tunnels = loaded.map { record in
                var tunnel = Self.makeTunnel(record)
                if let old = previous[record.id] {
                    tunnel.runtimeHealth = old.runtimeHealth
                    tunnel.lastError = old.lastError
                    tunnel.startFailure = old.startFailure
                }
                return tunnel
            }
            liveData = liveData.filter { id, _ in loaded.contains { $0.id == id } }
            loadError = nil
        } catch {
            loadError = Self.readable(error, fallback: String(localized: "Couldn\u{2019}t load your tunnels."))
        }
        hasLoaded = true
        updatePolling()
    }

    private static func makeTunnel(_ record: BackendTunnel) -> Tunnel {
        var tunnel = Tunnel(id: record.id, name: record.name, wgQuick: record.wgQuick, config: nil, parseError: nil,
                            preferences: record.preferences, state: record.state,
                            isProfileInstalled: record.isProfileInstalled)
        do {
            tunnel.config = try TunnelConfig(wgQuick: record.wgQuick, name: record.name)
        } catch {
            // The parser's message can quote the configuration, which an administrator's tunnel keeps private.
            tunnel.parseError = record.isProfileInstalled ? BackendError.invalidManagedConfiguration.errorDescription : Self.describe(error)
        }
        return tunnel
    }

    static func describe(_ error: Error) -> String {
        if let error = error as? WgQuickError { return error.localizedText }
        return String(localized: "This is not a valid WireGuard configuration.")
    }

    // MARK: Editing

    func nameConflict(_ name: String, excluding id: UUID?) -> String? {
        guard tunnels.contains(where: { $0.id != id && $0.name.compare(name, options: .caseInsensitive) == .orderedSame }) else { return nil }
        return String(localized: "A tunnel named \u{201C}\(name)\u{201D} already exists.")
    }

    /// Creates (id == nil) or updates a tunnel. Throws on invalid text or duplicate names.
    @discardableResult
    func save(id: UUID? = nil, name: String, wgQuick: String, preferences: TunnelPreferences? = nil,
              interactive: Bool = true) async throws -> UUID {
        await refreshPolicy()
        guard canEditTunnels, id.flatMap(tunnel).map(canModify) ?? true else { throw BackendError.managed }
        // One check for every way in: the editor, imports, the command line. It covers the name as well.
        let check = TunnelConfig.importCheck(wgQuick: wgQuick, name: name)
        if let problem = check.errors.first { throw BackendError.message(problem.localizedText) }
        if let error = nameConflict(name, excluding: id) { throw BackendError.message(error) }
        let tunnelID = id ?? UUID()
        let preferences = preferences ?? tunnel(tunnelID)?.preferences ?? TunnelPreferences()
        // A tunnel that is still connecting was started with the old text too.
        let wasUp = tunnel(tunnelID)?.isOnOrStarting ?? false
        // macOS takes up a change of the blocking flags reliably only with a new connection.
        let changed = tunnel(tunnelID).map {
            $0.wgQuick != wgQuick || $0.preferences.blockOutsideTunnel != preferences.blockOutsideTunnel
                || (blocksOutside($0) && $0.preferences.allowLocalNetwork != preferences.allowLocalNetwork)
        } ?? true
        do {
            try await backend.save(id: tunnelID, name: name, wgQuick: wgQuick, preferences: preferences)
        } catch {
            throw BackendError.message(Self.readable(error, fallback: String(localized: "Couldn\u{2019}t save the tunnel. Try again.")))
        }
        if wasUp {
            await reload()
            if changed { await restart(tunnelID, interactive: interactive) }
            return tunnelID
        }
        // Starts made by macOS (on demand, System Settings) carry no configuration, so the extension is
        // given its copy now, without connecting. Only then is on-demand switched on.
        var handOverError: String?
        do {
            try await backend.handOver(id: tunnelID, waitForSetup: false)
        } catch where preferences.onDemand {
            handOverError = Self.readable(error, fallback: BackendError.handOverFailed.errorDescription ?? "")
        } catch {
            // Without on-demand nothing is lost: the next start from the app carries the configuration.
        }
        await reload()
        if let handOverError { setError(handOverError, for: tunnelID) }
        return tunnelID
    }

    @discardableResult
    func duplicate(_ id: UUID) async throws -> UUID {
        await refreshPolicy()
        guard let tunnel = tunnel(id) else { throw BackendError.tunnelNotFound }
        guard canModify(tunnel) else { throw BackendError.managed }
        var preferences = tunnel.preferences
        preferences.onDemand = false
        return try await save(name: uniqueName(String(localized: "\(tunnel.name) Copy", comment: "Name given to a tunnel made with Duplicate. The placeholder is the original tunnel\u{2019}s name.")), wgQuick: tunnel.wgQuick, preferences: preferences)
    }

    func delete(_ id: UUID) async throws {
        await refreshPolicy()
        // Only a listed tunnel: under management the user's own are hidden, and kept.
        guard let tunnel = tunnel(id) else { throw BackendError.tunnelNotFound }
        guard canModify(tunnel) else { throw BackendError.managed }
        if tunnel.isOnOrStarting { try? await backend.stop(id: id) }
        do {
            try await backend.remove(id: id)
        } catch {
            throw BackendError.message(Self.readable(error, fallback: String(localized: "Couldn\u{2019}t delete the tunnel. Try again.")))
        }
        beginSession(id)
        await reload()
    }

    // MARK: Connection

    /// `interactive` callers (the UI) wait while the user approves the system extension;
    /// the CLI and Shortcuts get an error telling them what to approve instead.
    func connect(_ id: UUID, interactive: Bool = true) async {
        guard let tunnel = await startable(id) else { return }
        guard tunnel.config != nil else {
            setError(canModify(tunnel) ? String(localized: "The configuration is invalid. Edit the tunnel to fix it.")
                     : BackendError.invalidManagedConfiguration.errorDescription, for: id)
            return
        }
        setError(nil, for: id)
        if let index = tunnels.firstIndex(where: { $0.id == id }) { tunnels[index].startFailure = nil }
        do {
            try await backend.prepareToStart(waitForSetup: interactive)
            // Approving the extension can take minutes, in which the policy or the tunnel can change.
            guard await startable(id) != nil else { return }
            try await backend.start(id: id)
        } catch is CancellationError {
            // The user backed out of a system prompt; nothing to report.
        } catch {
            setError(Self.readable(error, fallback: String(localized: "Couldn\u{2019}t connect. Try again.")), for: id)
        }
    }

    func disconnect(_ id: UUID) async {
        await refreshPolicy()
        guard canToggle else { return }
        setError(nil, for: id)
        do {
            try await backend.stop(id: id)
        } catch {
            setError(Self.readable(error, fallback: String(localized: "Couldn\u{2019}t disconnect. Try again.")), for: id)
        }
    }

    func toggle(_ id: UUID, interactive: Bool = true) async {
        guard let tunnel = tunnel(id), tunnel.state != .disconnecting else { return }
        if tunnel.isOnOrStarting { await disconnect(id) } else { await connect(id, interactive: interactive) }
    }

    /// The tunnel, if the policy as it is now lets the user start it: on a managed Mac, only an administrator's.
    private func startable(_ id: UUID) async -> Tunnel? {
        await refreshPolicy()
        guard canToggle, let tunnel = tunnel(id), !policy.isManaged || tunnel.isProfileInstalled else { return nil }
        return tunnel
    }

    /// Asks the running extension to re-resolve endpoints and handshake again.
    func reconnect(_ id: UUID, interactive: Bool = true) async {
        await refreshPolicy()
        guard canToggle, let tunnel = tunnel(id) else { return }
        guard tunnel.isUp else { await connect(id, interactive: interactive); return }
        let fallback = String(localized: "Couldn\u{2019}t reconnect. Disconnect and connect again.")
        setError(nil, for: id)
        do {
            if case .failure(let message) = try await backend.send(.reconnect, to: id) {
                // The extension's wording can name endpoints, which an administrator's tunnel keeps private.
                setError(canModify(tunnel) ? message : fallback, for: id)
            }
        } catch {
            setError(Self.readable(error, fallback: fallback), for: id)
        }
    }

    /// Connects tunnels again that a replaced extension took down. Each is connected once macOS
    /// reports it down; one that on-demand has already brought back is left alone.
    func resume(_ ids: [UUID]) async {
        for id in ids {
            await waitUntilDown(id)
            guard tunnel(id)?.state == .disconnected else { continue }
            await connect(id, interactive: false)
        }
    }

    /// Full stop and start, needed after a configuration change.
    private func restart(_ id: UUID, interactive: Bool) async {
        await disconnect(id)
        await waitUntilDown(id)
        await connect(id, interactive: interactive)
    }

    /// Returns once macOS reports the tunnel disconnected, or after 5 seconds.
    private func waitUntilDown(_ id: UUID) async {
        for _ in 0..<50 {
            if tunnel(id)?.state == .disconnected { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    private static let log = Logger(subsystem: OxtunIdentifiers.appBundleID, category: "store")

    /// Turns any error into copy for the user. System errors we have no advice for are logged, not shown.
    private static func readable(_ error: Error, fallback: String) -> String {
        if let error = error as? any UserFacingError, let text = error.errorDescription { return text }
        if error is WgQuickError { return describe(error) }
        let nsError = error as NSError
        if nsError.domain == NEVPNErrorDomain {
            switch NEVPNError.Code(rawValue: nsError.code) {
            case .configurationInvalid: return String(localized: "macOS no longer has this tunnel\u{2019}s VPN configuration. Edit the tunnel and save it again.")
            case .configurationDisabled: return String(localized: "This tunnel is turned off in System Settings. Turn it on under VPN, then connect again.")
            case .configurationReadWriteFailed: return String(localized: "macOS did not allow \(OxtunProduct.name) to add a VPN configuration. Save again and choose Allow when macOS asks.", comment: "Error under a tunnel\u{2019}s name or in the editor footer. The placeholder is the app\u{2019}s name.")
            default: break
            }
        }
        log.error("\(nsError.domain, privacy: .public) \(nsError.code): \(Redactor.redact(nsError.localizedDescription), privacy: .public)")
        return fallback
    }

    private func setError(_ message: String?, for id: UUID) {
        guard let index = tunnels.firstIndex(where: { $0.id == id }), tunnels[index].lastError != message else { return }
        tunnels[index].lastError = message
        if let message { announceStatus(tunnels[index], message) }
    }

    private func announceStatus(_ tunnel: Tunnel, _ message: String) {
        announce(String(localized: "\(tunnel.name), \(message)"))
    }

    private func apply(state: TunnelSummary.State, to id: UUID) {
        guard let index = tunnels.firstIndex(where: { $0.id == id }) else { return }
        let previous = tunnels[index]
        guard state != previous.state else { return }
        if previous.state == .connecting, state == .disconnected {
            // A store-only start also ends disconnected. Only a real failure has a reason.
            Task {
                let reason = await backend.startFailure(id: id)
                guard let current = tunnel(id), current.state == .disconnected else { return }
                if let index = tunnels.firstIndex(where: { $0.id == id }) { tunnels[index].startFailure = reason }
                if reason != nil, current.lastError == nil {
                    announceStatus(current, String(localized: "Couldn\u{2019}t connect. Try again."))
                }
                if reason != nil { onNotice?(.failedToConnect, current) }
            }
        } else if state == .invalid || state == .disconnected {
            announceStatus(previous, state == .invalid ? String(localized: "Configuration unavailable") : DisplayHealth.off.label)
            if state == .disconnected, previous.isUp || previous.state == .disconnecting {
                Task {
                    // Only the extension giving up leaves a reason; turning the tunnel off does not.
                    guard await backend.startFailure(id: id) != nil, let current = tunnel(id), current.state == .disconnected else { return }
                    onNotice?(.stopped, current)
                }
            }
        }
        tunnels[index].state = state
        // `.connecting` is not always observed (on-demand starts), so any change to up also begins a session.
        if state == .connecting || (!previous.isUp && tunnels[index].isUp) || state == .disconnected || state == .invalid {
            tunnels[index].runtimeHealth = nil
            tunnels[index].startFailure = nil
            beginSession(id)
        }
        updatePolling()
    }

    /// Counters, history and events all start over with each session.
    private func beginSession(_ id: UUID) {
        liveData[id]?.reset()
    }

    // MARK: Polling

    func surfaceAppeared() {
        visibleSurfaces += 1
        // Start the loop over: it may be in its long sleep, and a freshly opened window needs a sample now
        // and one a second from here.
        if visibleSurfaces == 1, pollTask != nil { startPolling() }
    }

    func surfaceDisappeared() {
        visibleSurfaces = max(0, visibleSurfaces - 1)
    }

    /// One coalesced loop while anything is up; nothing runs when all tunnels are down.
    private func updatePolling() {
        let needed = tunnels.contains(where: \.isUp)
        if needed, pollTask == nil {
            startPolling()
        } else if !needed, let task = pollTask {
            task.cancel()
            pollTask = nil
        }
    }

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.pollOnce()
                // With nothing on screen only the menu bar icon needs the result, so poll rarely and let the system batch it.
                let visible = self.visibleSurfaces > 0
                try? await Task.sleep(for: .seconds(visible ? 1 : 5), tolerance: .milliseconds(visible ? 100 : 1500))
            }
        }
    }

    private func pollOnce() async {
        for id in tunnels.filter(\.isUp).map(\.id) {
            // Events are only read by diagnostics, which fetches them itself.
            await fetch(id, includeEvents: false)
        }
    }

    private func fetch(_ id: UUID, includeEvents: Bool) async {
        if let response = try? await backend.send(.status, to: id), case .status(let status) = response {
            record(status, for: id)
        }
        // The tunnel's latest events, every time, so they replace what was fetched before.
        if includeEvents, let response = try? await backend.send(.events, to: id), case .events(let events) = response {
            live(id).events = events
        }
    }

    private func record(_ status: TunnelRuntimeStatus, for id: UUID) {
        guard let index = tunnels.firstIndex(where: { $0.id == id }), tunnels[index].isUp else { return }
        var status = status
        let live = live(id)
        if let previous = live.runtime, previous.startedAt != status.startedAt {
            // The extension started a new session without the app seeing it stop.
            beginSession(id)
        }
        if status.stats.peers.contains(where: { $0.hasSession || $0.lastHandshakeAgeSecs != nil }) { live.hasCompletedHandshake = true }
        if !canModify(tunnels[index]) {
            // An administrator's tunnel shows its state only: no endpoints, peers or traffic counters,
            // in the app, its menu, diagnostics or the command line, which all read them from here.
            status.stats = EngineStats()
            status.resolvedEndpoints = [:]
        }
        let now = Date()
        let rx = status.stats.peers.reduce(UInt64(0)) { $0 + $1.rxBytes }
        let tx = status.stats.peers.reduce(UInt64(0)) { $0 + $1.txBytes }
        // Counters are cumulative; the first sample has no baseline and a restart resets them.
        if let last = live.counters, now.timeIntervalSince(last.date) > 0.2 {
            let interval = now.timeIntervalSince(last.date)
            live.samples.append(RateSample(date: now,
                                           rx: rx >= last.rx ? Double(rx - last.rx) / interval : 0,
                                           tx: tx >= last.tx ? Double(tx - last.tx) / interval : 0))
            if live.samples.count > Self.historyLength {
                live.samples.removeFirst(live.samples.count - Self.historyLength)
            }
        }
        live.counters = (now, rx, tx)
        live.runtime = status
        // The tunnel list itself only changes when health does, so the rest of the UI stays untouched.
        if tunnels[index].runtimeHealth != status.health {
            tunnels[index].runtimeHealth = status.health
            let tunnel = tunnels[index]
            if tunnel.health == .healthy || tunnel.health == .degraded {
                announceStatus(tunnel, tunnel.statusText)
            }
            if let notice = TunnelNotice.after(status.health, reportedStale: live.reportedStale) {
                live.reportedStale = notice == .stale
                onNotice?(notice, tunnel)
            }
        }
    }

    /// Brings status and timeline up to date now, for diagnostics generated without a visible window.
    func refresh(_ id: UUID) async {
        guard tunnel(id)?.isUp == true else { return }
        await fetch(id, includeEvents: true)
    }
}
