import Foundation
import OxtunKit

/// Owns the engine and every piece of mutable tunnel state for one
/// start/stop cycle. The provider is a thin shell around this actor.
///
/// Engine calls are awaited (they can block for seconds), so the actor stays
/// responsive and a stop can arrive at any `await`. Every method therefore
/// re-checks `phase` after suspending before it touches state again.
actor TunnelSession {
    private enum Phase {
        case idle, preparing, running, stopped
    }

    private static let tickInterval: Duration = .seconds(5)
    private static let pathDebounce: Duration = .seconds(1)
    private static let startResolveTimeout: TimeInterval = 5
    private static let resolveTimeout: TimeInterval = 10
    /// How long stopTunnel waits for the engine before letting it finish in the background.
    private static let stopTimeout: TimeInterval = 2
    /// How long a peer may go unanswered before recovery (rebind, re-resolve) starts.
    private static let staleAfter: Duration = .seconds(Int64(TunnelHealth.handshakeFreshnessSeconds))
    /// After a start, rebind, resume or reconfigure the engine has no session
    /// until the next handshake lands. For this long that is "reconnecting",
    /// not a failure: health and `reasserting` hold their values.
    private static let settleWindow: Duration = .seconds(15)

    /// How long a start waits for the first path update, which normally arrives at once.
    private static let firstPathTimeout: Duration = .seconds(1)

    private let environment: SessionEnvironment
    private let events: EventLog

    private var phase: Phase = .idle
    private var hooks: ProviderHooks?
    private var config: TunnelConfig?
    private var resolved: [String: String] = [:]
    private var engine: Engine?
    private var interfaceName: String?
    private var startedAt = Date()
    private var startedInstant: ContinuousClock.Instant
    private var lastStats = EngineStats()
    private var health: TunnelHealth = .waitingForNetwork
    private var reasserting = false
    /// `reasserting` only means something once the start completion has fired.
    private var startReported = false
    private var cancelled = false

    /// The last path update; nil until the first arrives.
    private var path: PathSnapshot?
    private var pathSatisfied: Bool { path?.satisfied ?? true }
    private var isAsleep = false
    /// The last physical interface index seen. Kept while the network is
    /// away, because sending none would unbind the engine's socket.
    private var bindInterfaceIndex: UInt32?
    /// The index the engine last accepted.
    private var appliedBindIndex: UInt32?
    /// What the debounced handling still owes. Only `changed` is reported, so a wake does not log a phantom one.
    private enum PathWork { case none, recheck, changed }
    private var pathWork = PathWork.none

    private var tickTask: Task<Void, Never>?
    private var pathTask: Task<Void, Never>?
    private var debounceTask: Task<Void, Never>?
    private var firstPathWaiter: CheckedContinuation<Void, Never>?

    private var tracks: [WGKey: PeerTrack] = [:]
    private var statsFailures = 0
    private var statsInFlight = false
    private var settleUntil: ContinuousClock.Instant?
    private var backoff = Backoff()
    /// The lookup pass under way, and the one asked for meanwhile.
    private enum ResolvePass { case idle, running, again(keepCurrent: Bool) }
    private var resolvePass = ResolvePass.idle
    /// The reconnect the app asked for, while it runs.
    private(set) var reconnecting: Task<Void, Never>?

    init(events: EventLog, environment: SessionEnvironment = .live) {
        self.events = events
        self.environment = environment
        startedInstant = environment.now()
    }

    // MARK: - Lifecycle

    /// Parses and validates the configuration and resolves endpoints, all
    /// before anything on the system is changed. A name that does not resolve
    /// is not fatal: the peer starts without an endpoint and recovery retries.
    ///
    /// `blocking`: macOS drops traffic outside the tunnel from the moment the
    /// tunnel starts connecting (`includeAllNetworks`).
    func prepare(wgQuick text: String, name: String, hooks: ProviderHooks, blocking: Bool = false) async throws -> NetworkPlan {
        guard phase == .idle else { throw TunnelError.cancelled }
        // The same check the app runs on import; profile-installed
        // configurations never pass through the app. The name is only a label
        // here (a tunnel id or server address), so a name finding never blocks.
        let check = TunnelConfig.importCheck(wgQuick: text, name: name)
        let issues = check.issues.filter { issue in
            if case .invalidName = issue.code { return false }
            return true
        }
        if let blocking = issues.first(where: { $0.severity == .error }) {
            let place = blocking.line.map { "line \($0): " } ?? ""
            throw TunnelError.invalidConfiguration(place + blocking.message)
        }
        guard let config = check.config else {
            throw TunnelError.invalidConfiguration("the configuration could not be read")
        }
        let plan = config.networkPlan()
        for issue in issues.filter({ !$0.isInformational }).prefix(5) {
            events.record(.warning, issue.message)
        }

        self.config = config
        self.hooks = hooks
        phase = .preparing

        // The engine binds its socket to the physical interface, so the path
        // has to be known before it starts; the first update arrives at once.
        startPathMonitor()
        let timeout = Task { [weak self, environment] in
            await environment.sleep(Self.firstPathTimeout)
            guard !Task.isCancelled else { return }
            await self?.firstPathKnown()
        }
        await withCheckedContinuation { firstPathWaiter = $0 }
        timeout.cancel()
        guard phase == .preparing else { throw TunnelError.cancelled }

        let names = hostnameEndpoints
        // Unscoped: the tunnel is not up yet, so nothing has to be bypassed.
        async let unscoped = environment.resolve(names, Self.startResolveTimeout, [:], nil)
        var resolved: [String: String] = [:]
        if blocking, let interface = path?.physicalInterface {
            // Apple does not document which lookups get past the block. The one through the
            // physical interface is the one recovery makes too; asking both ways costs no time.
            resolved = await environment.resolve(names, Self.startResolveTimeout, [:], interface)
        }
        resolved.merge(await unscoped) { scoped, _ in scoped }
        guard phase == .preparing else { throw TunnelError.cancelled }
        self.resolved = resolved

        for name in names.map(\.description) where resolved[name] == nil {
            events.record(.warning, "Could not resolve \(name); will keep trying")
        }
        return plan
    }

    /// Starts the engine on the utun the provider located.
    func start(tunFD: Int32, interfaceName: String) async throws {
        guard phase == .preparing, let config else { throw TunnelError.cancelled }
        let started: Engine
        do {
            let document = engineConfig()
            started = try await Engine.start(config: document, tunFD: tunFD)
            appliedBindIndex = document.bindInterfaceIndex
        } catch let failure as EngineFailure {
            throw TunnelError.engineStartFailed(failure.message)
        }
        guard phase == .preparing else {
            // Stopped while the engine was starting: do not leave it running.
            await started.stop(timeout: Self.stopTimeout)
            throw TunnelError.cancelled
        }
        engine = started
        self.interfaceName = interfaceName
        startedAt = Date()
        startedInstant = environment.now()
        beginSettling()
        health = allEndpointsUnresolved ? .waitingForNetwork : .handshaking
        phase = .running

        let peers = config.peers.count
        events.record(.started, "Tunnel started on \(interfaceName) with \(peers) peer\(peers == 1 ? "" : "s")")
        startTick()
        updateReasserting()
        // The network changed while the tunnel was starting, or its first
        // path only arrived once the engine had been given none.
        if pathWork != .none || bindInterfaceIndex != appliedBindIndex {
            if pathWork == .none { pathWork = .recheck }
            scheduleDebounce()
        }
    }

    /// The system now considers the tunnel connected; before this the
    /// provider's `reasserting` flag is ignored, so send the pending value.
    func startWasReported() {
        guard phase == .running else { return }
        startReported = true
        Log.session.info("start reported to the system; pending reasserting = \(self.reasserting, privacy: .public)")
        if reasserting {
            hooks?.setReasserting(true)
        }
    }

    func stop(reason: String) async {
        guard phase != .stopped else { return }
        let wasRunning = phase == .running
        phase = .stopped
        tickTask?.cancel()
        pathTask?.cancel()
        debounceTask?.cancel()
        tickTask = nil
        pathTask = nil
        debounceTask = nil
        hooks = nil
        // The private key need not outlive the session's use of it.
        config = nil
        firstPathKnown()

        // Taken out first: from here no other method can reach the engine.
        let engine = self.engine
        self.engine = nil
        if wasRunning {
            events.record(.stopped, "Tunnel stopped (\(reason))")
        }
        guard let engine else { return }
        let began = environment.now()
        let finished = await engine.stop(timeout: Self.stopTimeout)
        let elapsed = environment.now() - began
        let milliseconds = elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000
        if finished {
            Log.session.info("engine stopped in \(milliseconds, privacy: .public) ms")
        } else {
            Log.session.error("engine still busy after \(milliseconds, privacy: .public) ms; stop continues in the background")
        }
    }

    func sleep() async {
        guard phase == .running, !isAsleep, let engine else { return }
        isAsleep = true
        debounceTask?.cancel()
        events.record(.sleep, "System going to sleep; tunnel suspended")
        if !(await engine.suspend()) {
            Log.session.error("engine suspend failed")
        }
    }

    func wake() async {
        guard phase == .running, isAsleep, let engine else { return }
        isAsleep = false
        events.record(.wake, "System woke; tunnel resumed")
        beginSettling()
        let resumed = await engine.resume()
        guard phase == .running else { return }
        if !resumed {
            Log.session.warning("no socket yet after resume; the engine keeps retrying")
        }
        // The network usually differs or is still coming up after a wake:
        // run the path-change handling once things settle.
        if pathWork == .none { pathWork = .recheck }
        scheduleDebounce()
    }

    // MARK: - App messages

    func status() async -> ProviderResponse {
        guard phase == .running || phase == .preparing else {
            return .failure(TunnelError.notRunning.message)
        }
        _ = await sampleStats()
        return .status(currentStatus())
    }

    /// Answered at once: the rebind and the lookups can take longer than
    /// the app waits for a reply. A reconnect already under way absorbs another.
    func reconnect() -> ProviderResponse {
        guard phase == .running, engine != nil else {
            return .failure(TunnelError.notRunning.message)
        }
        guard reconnecting == nil else { return .ok }
        events.record(.reconnect, "Reconnect requested")
        reconnecting = Task {
            backoff = Backoff()
            await rebind(reason: "reconnect")
            // A fresh answer, not the address in use: that one may be the dead one.
            await refreshEndpoints(hostnameEndpoints, reason: "reconnect", keepCurrent: false)
            reconnecting = nil
        }
        return .ok
    }

    private func currentStatus() -> TunnelRuntimeStatus {
        return TunnelRuntimeStatus(
            health: health, interfaceName: interfaceName, stats: lastStats,
            resolvedEndpoints: resolved, startedAt: startedAt, engineVersion: Engine.version)
    }

    // MARK: - Engine helpers

    /// The one place the engine document is built.
    private func engineConfig() -> EngineConfig {
        guard let config else { preconditionFailure("engine configuration requested before prepare") }
        var document = EngineConfig(tunnel: config, resolved: resolved,
                                    mtu: config.interface.mtu ?? NetworkPlan.defaultMTU)
        // Pins the engine's UDP socket to the physical interface, so a full
        // tunnel cannot route the engine's own packets into itself.
        document.bindInterfaceIndex = bindInterfaceIndex
        return document
    }

    private var isSettling: Bool {
        settleUntil.map { environment.now() < $0 } ?? false
    }

    /// Called whenever we make the engine drop its sessions and handshake again.
    private func beginSettling() {
        settleUntil = environment.now() + Self.settleWindow
    }

    /// Rebinds the engine's sockets. If the socket cannot be bound yet the
    /// engine keeps retrying by itself and reports it through `transportUp`,
    /// so nothing is retried from here.
    private func rebind(reason: String) async {
        guard phase == .running, let engine else { return }
        beginSettling()
        let bound = await engine.rebind()
        guard phase == .running else { return }
        if bound {
            Log.recovery.info("sockets rebound (\(reason, privacy: .public))")
        } else {
            Log.recovery.warning("no socket yet after rebind (\(reason, privacy: .public)); the engine keeps retrying")
        }
    }

    /// Sends the current engine document. nil when the engine applied it.
    private func sendEngineConfig(to engine: Engine) async -> EngineFailure? {
        let document = engineConfig()
        let failure = await engine.reconfigure(document)
        if failure == nil { appliedBindIndex = document.bindInterfaceIndex }
        return failure
    }

    /// Moves the engine to the new physical interface. A changed index makes
    /// the engine open a new socket and handshake with every peer by itself,
    /// so true means no rebind is needed on top.
    private func moveToNewInterface() async -> Bool {
        guard phase == .running, let engine else { return false }
        beginSettling()
        let failure = await sendEngineConfig(to: engine)
        guard phase == .running else { return false }
        if let failure {
            events.record(.warning, "Could not move the tunnel to the new network interface: \(failure.message)")
            return false
        }
        Log.recovery.info("engine moved to interface index \(self.appliedBindIndex ?? 0, privacy: .public)")
        return true
    }

    // MARK: - Health tick

    private func startTick() {
        tickTask = Task { [weak self, environment] in
            while !Task.isCancelled {
                await environment.sleep(TunnelSession.tickInterval)
                guard !Task.isCancelled, let self else { return }
                await self.tick()
            }
        }
    }

    func tick() async {
        if await sampleStats() {
            await recover()
        }
    }

    /// One statistics poll, for the tick and the app's status requests alike,
    /// so each counts towards the dead-engine check. If a poll is already
    /// inside the engine (it can block for seconds), nothing new is asked and
    /// the last sample stands. True when a fresh sample was taken in.
    private func sampleStats() async -> Bool {
        guard phase == .running, !isAsleep, !statsInFlight, let engine else { return false }
        statsInFlight = true
        let stats = await engine.stats()
        statsInFlight = false
        guard phase == .running, !isAsleep else { return false }
        guard let stats else {
            statsFailures += 1
            // NULL means the engine stopped or hit its internal 15 s timeout, and
            // an undecodable document looks the same. Two misses are tolerated;
            // three in a row means the engine is not coming back.
            Log.session.warning("engine returned no statistics (\(self.statsFailures, privacy: .public) in a row)")
            if statsFailures >= 3 {
                cancelTunnel(.engineStopped)
            }
            return false
        }
        statsFailures = 0
        ingest(stats)
        if stats.tunClosed {
            cancelTunnel(.interfaceGone)
            return false
        }
        return true
    }

    /// Asks the system to tear the tunnel down, once.
    private func cancelTunnel(_ error: TunnelError) {
        guard !cancelled else { return }
        cancelled = true
        events.record(.error, error.message)
        hooks?.cancelTunnel(error.nsError)
    }

    /// Folds a stats document into health, events and `reasserting`.
    private func ingest(_ stats: EngineStats) {
        guard let config else { return }
        lastStats = stats
        let now = environment.now()
        let samples = self.samples

        for (index, peer) in config.peers.enumerated() {
            guard let sample = samples[peer.publicKey] else { continue }
            var track = tracks[peer.publicKey] ?? PeerTrack()
            // Peers are named by position and endpoint; public keys stay out of events.
            let label = "peer \(index + 1)" + (peer.endpoint.map { " (\($0.description))" } ?? "")
            for change in track.update(with: sample, keepalive: Self.keepalive(of: peer), now: now,
                                       quietRecovery: Self.settleWindow) {
                switch change {
                case .firstHandshake:
                    events.record(.handshake, "Handshake completed with \(label)")
                case .reestablished(let seconds):
                    events.record(.handshake, "Handshake re-established with \(label) after \(seconds) s")
                case .endpointChanged(let from, let to):
                    events.record(.endpointChanged, "\(label) endpoint changed from \(from) to \(to)")
                }
            }
            tracks[peer.publicKey] = track
        }

        let peers = peerStates()
        let assessed = TunnelAssessment.health(
            pathSatisfied: pathSatisfied, allEndpointsUnresolved: allEndpointsUnresolved,
            transportDown: transportDown, conditions: peers.map(\.condition),
            everHandshaked: stats.peers.contains { $0.lastHandshakeAgeSecs != nil },
            settling: settling(peers), previous: health)
        if assessed != health {
            Log.session.info("health \(self.health.rawValue, privacy: .public) -> \(assessed.rawValue, privacy: .public)")
            health = assessed
        }
        updateReasserting()
    }

    /// The last sample of each peer, by key.
    private var samples: [WGKey: EngineStats.Peer] {
        Dictionary(lastStats.peers.map { ($0.publicKey, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// Each configured peer's condition, and for how long it has owed a handshake.
    private func peerStates() -> [(peer: PeerConfig, condition: PeerCondition, silence: Duration)] {
        let now = environment.now()
        let samples = self.samples
        return (config?.peers ?? []).map { peer in
            let condition = PeerCondition(sample: samples[peer.publicKey], keepalive: Self.keepalive(of: peer))
            let silence = (tracks[peer.publicKey] ?? PeerTrack()).silence(now: now, startedAt: startedInstant)
            return (peer, condition, silence)
        }
    }

    /// Sessions being re-established on purpose, or a peer that only just
    /// started owing one (an idle tunnel sending again): not a failure yet.
    private func settling(_ peers: [(peer: PeerConfig, condition: PeerCondition, silence: Duration)]) -> Bool {
        isSettling || peers.contains { $0.condition == .unanswered && $0.silence < Self.settleWindow }
    }

    /// A peer without an endpoint waits to be contacted; its keepalive
    /// cannot start a session, so none is expected.
    private static func keepalive(of peer: PeerConfig) -> UInt16? {
        peer.endpoint == nil ? nil : peer.persistentKeepalive
    }

    /// The engine has no UDP socket although it should. `transportUp` is also
    /// false while suspended or without peers, which is not a failure.
    private var transportDown: Bool {
        !lastStats.transportUp && !isAsleep && !(config?.peers.isEmpty ?? true)
    }

    private func updateReasserting() {
        let peers = peerStates()
        let desired = phase == .running && !isAsleep && TunnelAssessment.reasserting(
            pathSatisfied: pathSatisfied, health: health, transportDown: transportDown,
            conditions: peers.map(\.condition), settling: settling(peers), current: reasserting)
        guard desired != reasserting else { return }
        reasserting = desired
        Log.session.info("reasserting = \(desired, privacy: .public)")
        if startReported {
            hooks?.setReasserting(desired)
        }
    }

    // MARK: - Recovery

    private var hostnameEndpoints: [Endpoint] {
        (config?.peers ?? []).compactMap(\.endpoint).filter { !$0.isIPLiteral }
    }

    /// True when every peer endpoint is a name that has not resolved; a
    /// literal endpoint never needs resolving.
    private var allEndpointsUnresolved: Bool {
        let endpoints = (config?.peers ?? []).compactMap(\.endpoint)
        return !endpoints.isEmpty && endpoints.allSatisfy { !$0.isIPLiteral && resolved[$0.description] == nil }
    }

    /// One recovery step per backoff interval: rebind when every peer has
    /// stalled (a dead NAT mapping is as likely as a moved address, and is the
    /// only cure for an IP-literal endpoint), and re-resolve the names involved.
    private func recover() async {
        let peers = peerStates()
        // Should have a session and had no handshake for the stale period.
        let stalled = peers.filter { $0.condition == .unanswered && $0.silence >= Self.staleAfter }.map(\.peer)
        let unresolved = hostnameEndpoints.filter { resolved[$0.description] == nil }
        guard !stalled.isEmpty || !unresolved.isEmpty else {
            backoff = Backoff()
            return
        }
        guard pathSatisfied else { return }
        guard let delay = backoff.step(at: environment.now()) else { return }
        Log.recovery.info("recovery step: \(stalled.count, privacy: .public) stalled peer(s), \(unresolved.count, privacy: .public) unresolved name(s), transport up \(self.lastStats.transportUp, privacy: .public); next in \(delay.components.seconds, privacy: .public) s")

        // A rebind makes every peer handshake again, so stalled peers only
        // justify one while no other peer is connected. Without a socket the
        // engine is already retrying the bind itself; do not stack on that.
        if !stalled.isEmpty && !peers.contains(where: { $0.condition == .connected }) && !transportDown {
            await rebind(reason: "no handshake")
        }
        // A stalled peer's address in use may be the dead one; take a fresh answer.
        let names = stalled.compactMap(\.endpoint).filter { !$0.isIPLiteral } + unresolved
        await refreshEndpoints(names, reason: "recovery", keepCurrent: stalled.isEmpty)
    }

    /// Re-resolves `endpoints` and pushes a new configuration to the engine for
    /// each literal that changed. A failed lookup keeps the address already in use.
    /// `keepCurrent` keeps it also when it is still among the answers, so
    /// round-robin DNS does not look like a change.
    private func refreshEndpoints(_ endpoints: [Endpoint], reason: String, keepCurrent: Bool = true) async {
        guard !endpoints.isEmpty, phase == .running else { return }
        switch resolvePass {
        case .idle: break
        // Coalesce: the running pass redoes everything once it finishes, afresh if any caller asked for that.
        case .running: resolvePass = .again(keepCurrent: keepCurrent); return
        case .again(let keep): resolvePass = .again(keepCurrent: keep && keepCurrent); return
        }
        defer { resolvePass = .idle }

        var pending = Array(Set(endpoints))
        var keep = keepCurrent
        while true {
            resolvePass = .running
            let fresh = await environment.resolve(pending, Self.resolveTimeout, keep ? resolved : [:],
                                                  path?.physicalInterface)
            guard phase == .running else { return }
            await apply(fresh, for: pending, reason: reason)
            guard phase == .running, case .again(let next) = resolvePass else { return }
            pending = hostnameEndpoints
            keep = keep && next
        }
    }

    /// Applies each changed literal on its own, so an address the engine
    /// rejects for one peer cannot hold back a good change for another.
    private func apply(_ fresh: [String: String], for endpoints: [Endpoint], reason: String) async {
        for endpoint in endpoints {
            guard phase == .running, let engine else { return }
            let name = endpoint.description
            guard let literal = fresh[name] else {
                Log.recovery.warning("could not resolve \(name, privacy: .private) (\(reason, privacy: .public))")
                continue
            }
            let previous = resolved[name]
            guard previous != literal else { continue }

            resolved[name] = literal
            let failure = await sendEngineConfig(to: engine)
            guard phase == .running else { return }
            if let failure {
                // Put it back so the next attempt sees the change again.
                resolved[name] = previous
                events.record(.error, "Could not apply the new address for \(name): \(failure.message)")
            } else {
                beginSettling()
                events.record(
                    .endpointChanged, "\(name) now resolves to \(literal)" + (previous.map { " (was \($0))" } ?? ""))
            }
        }
    }

    // MARK: - Network path

    private func startPathMonitor() {
        let updates = environment.paths()
        pathTask = Task { [weak self] in
            for await snapshot in updates {
                guard let self else { return }
                await self.pathUpdated(snapshot)
            }
        }
    }

    /// Lets `prepare` go on: the first path arrived, the wait timed out, or the session stopped.
    private func firstPathKnown() {
        firstPathWaiter?.resume()
        firstPathWaiter = nil
    }

    func pathUpdated(_ snapshot: PathSnapshot) {
        guard phase == .running || phase == .preparing else { return }
        let first = path == nil
        let changed = snapshot.signature != path?.signature
        Log.recovery.info("path update: \(snapshot.signature, privacy: .private) (\(first ? "baseline" : changed ? "changed" : "unchanged", privacy: .public))")
        path = snapshot
        if let index = snapshot.physicalInterface.map({ if_nametoindex($0) }), index != 0 {
            bindInterfaceIndex = index
        }
        updateReasserting()
        firstPathKnown()
        // The first update is the baseline the engine starts on, unless it
        // started before the update arrived, without the interface.
        let moved = phase == .running && bindInterfaceIndex != appliedBindIndex
        guard (!first && changed) || moved else { return }
        // The work stays owed through a debounced A -> B -> A flap: the sockets
        // still need rebinding even though the signature ends where it began.
        if !first && changed { pathWork = .changed } else if pathWork == .none { pathWork = .recheck }
        scheduleDebounce()
    }

    private func scheduleDebounce() {
        debounceTask?.cancel()
        debounceTask = Task { [weak self, environment] in
            await environment.sleep(TunnelSession.pathDebounce)
            guard !Task.isCancelled, let self else { return }
            await self.handlePathChange()
        }
    }

    func handlePathChange() async {
        // While asleep the work stays owed; wake() schedules this again.
        guard phase == .running, pathWork != .none, !isAsleep else { return }
        if pathWork == .changed {
            events.record(.networkChanged, "Network changed: \(path?.summary ?? "")")
        }
        pathWork = .none
        guard pathSatisfied else { return }

        backoff = Backoff()
        // Same interface on a new network, or a wake: rebind. A new interface
        // needs its index sent instead; rebind only re-applies the stored one.
        let moved = bindInterfaceIndex != appliedBindIndex
        if !moved {
            await rebind(reason: "network change")
        } else if !(await moveToNewInterface()) {
            await rebind(reason: "network change")
        }
        await refreshEndpoints(hostnameEndpoints, reason: "network change")
    }
}
