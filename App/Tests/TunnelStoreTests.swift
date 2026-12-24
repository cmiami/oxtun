import Foundation
import Testing
import OxtunKit
@testable import OxtunAppCore

/// A backend that answers from memory and can hold a load or a start halfway, while the test changes the policy.
@MainActor
private final class FakeBackend: TunnelBackend {
    var onStateChange: ((UUID, TunnelSummary.State) -> Void)?
    var onConfigurationsChanged: (() -> Void)?
    var records: [BackendTunnel] = []
    /// Answers by request, so the store's own polling takes nothing meant for the test.
    var statusReply = ProviderResponse.ok
    var eventReplies: [ProviderResponse] = []
    var reconnectReplies: [ProviderResponse] = []
    var failureReason: String?
    var holdsLoad = false
    var holdsPreparation = false
    var stopsAtOnce = false
    private(set) var statusRequests = 0
    private(set) var suspensions = 0
    private(set) var started: [UUID] = []
    private(set) var removed: [UUID] = []
    private var held: CheckedContinuation<Void, Never>?

    var isHolding: Bool { held != nil }

    func release() {
        held?.resume()
        held = nil
    }

    private func hold() async { await withCheckedContinuation { held = $0 } }

    func loadAll() async throws -> [BackendTunnel] {
        if holdsLoad { holdsLoad = false; await hold() }
        return records
    }

    func prepareToStart(waitForSetup: Bool) async throws {
        if holdsPreparation { holdsPreparation = false; await hold() }
    }

    func start(id: UUID) async throws { started.append(id) }
    func save(id: UUID, name: String, wgQuick: String, preferences: TunnelPreferences) async throws {}
    func remove(id: UUID) async throws { removed.append(id) }
    func handOver(id: UUID, waitForSetup: Bool) async throws {}
    func stop(id: UUID) async throws { if stopsAtOnce { onStateChange?(id, .disconnected) } }
    func suspendUserTunnels() async { suspensions += 1 }
    func startFailure(id: UUID) async -> String? { failureReason }
    func send(_ request: ProviderRequest, to id: UUID) async throws -> ProviderResponse {
        switch request {
        case .status:
            statusRequests += 1
            return statusReply
        case .events: return eventReplies.isEmpty ? .ok : eventReplies.removeFirst()
        case .reconnect: return reconnectReplies.isEmpty ? .ok : reconnectReplies.removeFirst()
        case .store, .prune: return .ok
        }
    }
}

private final class TestPolicy: ManagedPreferenceSource {
    var managed = false
    var blocking = false

    func forcedValue(forKey key: String) -> ForcedPreference {
        if key == ManagedPolicyKey.blockOutsideTunnel, blocking { return .bool(true) }
        return key == ManagedPolicyKey.managed && managed ? .bool(true) : .notForced
    }
}

private func record(_ name: String, state: TunnelSummary.State = .disconnected, profile: Bool = false) -> BackendTunnel {
    let key = WGKey.generatePrivate()
    let text = "[Interface]\nPrivateKey = \(key.base64)\nAddress = 10.0.0.2/32\n\n[Peer]\nPublicKey = \(key.publicKey.base64)\nEndpoint = vpn.example.com:51820\nAllowedIPs = 10.0.0.0/8\n"
    return BackendTunnel(id: UUID(), name: name, wgQuick: text, preferences: TunnelPreferences(), state: state, isProfileInstalled: profile)
}

private func status(peers: [EngineStats.Peer] = [], resolved: [String: String] = [:]) -> TunnelRuntimeStatus {
    TunnelRuntimeStatus(health: .healthy, interfaceName: "utun9", stats: EngineStats(listenPort: 51_820, peers: peers),
                        resolvedEndpoints: resolved, startedAt: Date(timeIntervalSince1970: 1_000), engineVersion: "test")
}

@MainActor
private func untilHolding(_ backend: FakeBackend) async {
    while !backend.isHolding { await Task.yield() }
}

@MainActor
@Suite struct TunnelStoreTests {
    @Test func managementBegunDuringTheFirstLoadHidesTheUsersTunnels() async {
        let backend = FakeBackend()
        let policy = TestPolicy()
        let own = record("Own"), assigned = record("Assigned", profile: true)
        backend.records = [own, assigned]
        let store = TunnelStore(backend: backend, policySource: policy)
        backend.holdsLoad = true
        let load = Task { await store.ensureLoaded() }
        await untilHolding(backend)
        policy.managed = true
        await store.refreshPolicy()
        backend.release()
        await load.value
        #expect(store.tunnels.map(\.id) == [assigned.id])
        #expect(backend.suspensions == 1)
    }

    @Test func everyManagedReloadSuspendsTheUsersTunnelsAgain() async {
        let backend = FakeBackend()
        let policy = TestPolicy()
        policy.managed = true
        backend.records = [record("Own")]
        let store = TunnelStore(backend: backend, policySource: policy)
        await store.ensureLoaded()
        await store.reload()
        #expect(backend.suspensions == 2)
    }

    @Test func aStartWaitingForSetupChecksThePolicyAgain() async {
        let backend = FakeBackend()
        let policy = TestPolicy()
        let own = record("Own")
        backend.records = [own]
        let store = TunnelStore(backend: backend, policySource: policy)
        await store.ensureLoaded()
        backend.holdsPreparation = true
        let connect = Task { await store.connect(own.id) }
        await untilHolding(backend)
        policy.managed = true
        backend.release()
        await connect.value
        #expect(backend.started.isEmpty)
    }

    @Test func aTunnelHiddenByManagementCannotBeDeleted() async {
        let backend = FakeBackend()
        let policy = TestPolicy()
        policy.managed = true
        let own = record("Own")
        backend.records = [own]
        let store = TunnelStore(backend: backend, policySource: policy)
        await store.ensureLoaded()
        await #expect(throws: BackendError.self) { try await store.delete(own.id) }
        #expect(backend.removed.isEmpty)
    }

    @Test func anAdministratorsTunnelKeepsNoPeersEndpointsOrCounters() async throws {
        let backend = FakeBackend()
        let assigned = record("Assigned", state: .connected, profile: true)
        backend.records = [assigned]
        let peer = EngineStats.Peer(publicKey: WGKey.generatePrivate().publicKey, endpoint: "203.0.113.7:51820",
                                    lastHandshakeAgeSecs: 5, hasSession: true, rxBytes: 1_000, txBytes: 2_000)
        backend.statusReply = .status(status(peers: [peer], resolved: ["vpn.example.com:51820": "203.0.113.7:51820"]))
        let store = TunnelStore(backend: backend, policySource: TestPolicy())
        await store.ensureLoaded()
        await store.refresh(assigned.id)
        let runtime = try #require(store.live(assigned.id).runtime)
        #expect(runtime.health == .healthy)
        #expect(runtime.stats.peers.isEmpty)
        #expect(runtime.resolvedEndpoints.isEmpty)
        #expect(store.summaries.first?.runtime?.stats.peers.isEmpty == true)
        #expect(store.summaries.first?.hasCompletedHandshake == true)
    }

    @Test func aSuccessfulReconnectClearsTheEarlierError() async {
        let backend = FakeBackend()
        let own = record("Own", state: .connected)
        backend.records = [own]
        backend.reconnectReplies = [.failure("no answer"), .ok]
        let store = TunnelStore(backend: backend, policySource: TestPolicy())
        await store.ensureLoaded()
        await store.reconnect(own.id)
        #expect(store.tunnel(own.id)?.lastError == "no answer")
        await store.reconnect(own.id)
        #expect(store.tunnel(own.id)?.lastError == nil)
    }

    @Test func changingTheKillSwitchRestartsARunningTunnel() async throws {
        let backend = FakeBackend()
        let own = record("Own", state: .connected)
        backend.records = [own]
        let store = TunnelStore(backend: backend, policySource: TestPolicy())
        await store.ensureLoaded()
        var preferences = TunnelPreferences()
        preferences.group = "Work"
        // Of no consequence while nothing is blocked.
        preferences.allowLocalNetwork = false
        try await store.save(id: own.id, name: "Own", wgQuick: own.wgQuick, preferences: preferences)
        #expect(backend.started.isEmpty)
        preferences.blockOutsideTunnel = true
        backend.stopsAtOnce = true
        try await store.save(id: own.id, name: "Own", wgQuick: own.wgQuick, preferences: preferences)
        #expect(backend.started == [own.id])
    }

    @Test func theSummarySaysWhetherATunnelBlocks() async {
        let backend = FakeBackend()
        let policy = TestPolicy()
        var blocking = record("Blocking", state: .connected)
        blocking.preferences.blockOutsideTunnel = true
        let assigned = record("Assigned", profile: true)
        backend.records = [blocking, record("Plain"), assigned]
        let store = TunnelStore(backend: backend, policySource: policy)
        await store.ensureLoaded()
        #expect(store.summaries.map(\.blocksOutsideTunnel) == [true, false, false])
        #expect(store.isBlocking)
        // The policy covers the user's tunnels; a profile's carries its own flags.
        policy.blocking = true
        await store.refreshPolicy()
        #expect(store.summaries.map(\.blocksOutsideTunnel) == [true, true, false])
    }

    @Test func eventsReplaceThoseFetchedBefore() async {
        let backend = FakeBackend()
        let own = record("Own", state: .connected)
        backend.records = [own]
        let first = TunnelEvent(id: 1, date: Date(), kind: .started, message: "first")
        let second = TunnelEvent(id: 1, date: Date(), kind: .started, message: "second")
        backend.statusReply = .status(status())
        backend.eventReplies = [.events([first]), .events([second])]
        let store = TunnelStore(backend: backend, policySource: TestPolicy())
        await store.ensureLoaded()
        await store.refresh(own.id)
        await store.refresh(own.id)
        #expect(store.live(own.id).events == [second])
    }

    @Test func aStaleTunnelIsReportedOnceAndSoIsItsRecovery() async {
        let backend = FakeBackend()
        let own = record("Own", state: .connected)
        backend.records = [own]
        backend.statusReply = .status(status())
        let store = TunnelStore(backend: backend, policySource: TestPolicy())
        var notices: [TunnelNotice] = []
        store.onNotice = { notice, _ in notices.append(notice) }
        await store.ensureLoaded()
        for health in [TunnelHealth.healthy, .stale, .stale, .healthy] {
            var report = status()
            report.health = health
            backend.statusReply = .status(report)
            await store.refresh(own.id)
        }
        #expect(notices == [.stale, .recovered])
    }

    @Test func onlyAnEndWithAReasonIsReported() async throws {
        let backend = FakeBackend()
        let own = record("Own", state: .connected)
        backend.records = [own]
        let store = TunnelStore(backend: backend, policySource: TestPolicy())
        var notices: [TunnelNotice] = []
        store.onNotice = { notice, _ in notices.append(notice) }
        await store.ensureLoaded()
        // Turned off by the user, then ended by the extension while up, then while connecting.
        backend.onStateChange?(own.id, .disconnecting)
        backend.onStateChange?(own.id, .disconnected)
        try await Task.sleep(for: .milliseconds(50))
        #expect(notices.isEmpty)
        backend.failureReason = "reason"
        for state in [TunnelSummary.State.connected, .disconnecting, .disconnected] { backend.onStateChange?(own.id, state) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(notices == [.stopped])
        for state in [TunnelSummary.State.connecting, .disconnected] { backend.onStateChange?(own.id, state) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(notices == [.stopped, .failedToConnect])
    }

    @Test func theFirstWindowStartsTheFastPollingAtOnce() async throws {
        let backend = FakeBackend()
        backend.records = [record("Own", state: .connected)]
        backend.statusReply = .status(status())
        let store = TunnelStore(backend: backend, policySource: TestPolicy())
        await store.ensureLoaded()
        while backend.statusRequests == 0 { await Task.yield() }
        // Let the loop enter its long sleep, the one for when nothing is on screen.
        try await Task.sleep(for: .milliseconds(100))
        store.surfaceAppeared()
        let deadline = ContinuousClock().now + .seconds(3)
        while backend.statusRequests < 3, ContinuousClock().now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        // The hidden poll, the one on appearing, and the next a second later.
        #expect(backend.statusRequests >= 3)
    }

    @Test func resumeStartsATunnelOnceItIsDown() async {
        let backend = FakeBackend()
        let own = record("Own", state: .connected)
        backend.records = [own]
        let store = TunnelStore(backend: backend, policySource: TestPolicy())
        await store.ensureLoaded()
        let resume = Task { await store.resume([own.id]) }
        for _ in 0..<10 { await Task.yield() }
        #expect(backend.started.isEmpty)
        backend.onStateChange?(own.id, .disconnected)
        await resume.value
        #expect(backend.started == [own.id])
    }
}

@MainActor
@Suite struct RemovedTunnelSweepTests {
    private let kept = UUID(), removed = UUID()

    private func forgotten(_ reply: ProviderResponse?, mayForget: Bool = true) async -> [UUID] {
        let listing = TunnelListing(tunnelIDs: [kept], listedAt: Date())
        var sent: [ProviderRequest] = [], forgotten: [UUID] = []
        await RemovedTunnelSweep.run(
            listing: listing, stored: [kept, removed],
            send: { request in
                sent.append(request)
                guard let reply else { throw BackendError.timedOut }
                return reply
            },
            mayForget: { _ in mayForget }, forget: { forgotten.append($0) })
        #expect(sent == [.prune(listing)])
        return forgotten
    }

    @Test func onlyUnlistedTunnelsAreForgottenOnceTheExtensionConfirms() async {
        #expect(await forgotten(.ok) == [removed])
    }

    @Test func nothingIsForgottenUntilTheExtensionConfirms() async {
        #expect(await forgotten(.failure("Unreadable request")).isEmpty)
        #expect(await forgotten(nil).isEmpty)
    }

    @Test func aTunnelSavedMeanwhileIsNotForgotten() async {
        #expect(await forgotten(.ok, mayForget: false).isEmpty)
    }
}

@Suite struct LocalNetworkTests {
    @Test func aNetmaskCutShortByTheKernelReadsOnlyItsOwnBytes() {
        // sockaddr_in for 255.255.255.0 as getifaddrs gives it: sa_len 7, family AF_INET, port, three mask bytes.
        let mask: [UInt8] = [7, UInt8(AF_INET), 0, 0, 255, 255, 255]
        #expect(RouteTable.prefixLength(mask[...], family: AF_INET) == 24)
    }
}
