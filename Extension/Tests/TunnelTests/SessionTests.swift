import FakeEngine
import Foundation
import NetworkExtension
import OxtunKit
import Testing
import os
@testable import OxtunTunnelCore

/// Everything that drives the fake engine (one per process) lives in this
/// one serialized suite.
@Suite(.serialized, .timeLimit(.minutes(1))) struct SessionTests {
    init() {
        fake_reset()
    }

    @Test func linksTheFakeEngine() {
        #expect(Engine.version.hasPrefix("fake-engine"))
    }

    @Test func keysReachTheEngineWithoutEscapes() async throws {
        let key = try #require(WGKey(rawValue: Data(repeating: 0xFF, count: 32)))
        #expect(key.base64.contains("/"))
        let engine = try await Engine.start(
            config: EngineConfig(privateKey: key, mtu: 1420, peers: [EngineConfig.Peer(publicKey: key)]), tunFD: -1)
        // The fake keeps the document's bytes as they are, so an escape would show.
        #expect(Fake.privateKey == key.base64)
        await engine.stop(timeout: 5)
    }

    // MARK: Health over a session's life

    @Test func tunnelWithoutKeepaliveIsHealthyBeforeAndAfterUse() async throws {
        let harness = Harness()
        try await harness.start(Sample.config())
        #expect(fake_bind_index() == TestNetwork.loopbackIndex)

        await harness.session.tick()
        #expect(await harness.health() == .healthy)

        fake_set_peer(1, 0, 1)
        await harness.session.tick()
        #expect(await harness.health() == .healthy)
        #expect(harness.events(.handshake) == ["Handshake completed with peer 1 (192.0.2.1:51820)"])

        // The session expires with nothing to send: still nothing wrong, and nothing to recover.
        fake_set_peer(0, 0, 2400)
        for _ in 0..<5 {
            harness.clock.advance(600)
            await harness.session.tick()
            #expect(await harness.health() == .healthy)
        }
        #expect(Fake.calls == "")
        #expect(harness.events(.handshake).count == 1)
        await harness.session.stop(reason: "test")
        #expect(fake_misuse() == 0)
    }

    @Test func unansweredKeepalivePeerIsReboundWithBackoff() async throws {
        let harness = Harness()
        fake_set_peer(0, 1, -1)
        fake_set_rebind_failures(2)
        try await harness.start(Sample.config(keepalive: true))

        await harness.session.tick()
        #expect(await harness.health() == .handshaking)
        harness.clock.advance(179)
        await harness.session.tick()
        #expect(fake_rebinds() == 0)

        // Stale after 180 s: the first recovery step. A rebind that reports
        // "no socket yet" is not retried outside the backoff.
        harness.clock.advance(2)
        await harness.session.tick()
        #expect(fake_rebinds() == 1)
        // The first delay is 5 s with 20 % jitter either way, the second 10 s.
        harness.clock.advance(3)
        await harness.session.tick()
        #expect(fake_rebinds() == 1)
        harness.clock.advance(4)
        await harness.session.tick()
        #expect(fake_rebinds() == 2)
        harness.clock.advance(7)
        await harness.session.tick()
        #expect(fake_rebinds() == 2)
        harness.clock.advance(6)
        await harness.session.tick()
        #expect(fake_rebinds() == 3)
        #expect(await harness.health() == .handshaking)

        // Without a socket the engine retries the bind itself; nothing is stacked on that.
        fake_set_transport_up(0)
        for _ in 0..<4 {
            harness.clock.advance(200)
            await harness.session.tick()
        }
        #expect(fake_rebinds() == 3)
        #expect(await harness.health() == .stale)
        await harness.session.stop(reason: "test")
    }

    @Test func reconnectWakeAndOutage() async throws {
        let harness = Harness()
        let peer = "peer 1 (192.0.2.1:51820)"
        fake_set_peer(1, 0, 1)
        fake_set_drop_session_on_rebind(1)
        try await harness.start(Sample.config(keepalive: true))
        await harness.session.tick()
        #expect(await harness.health() == .healthy)
        #expect(harness.events(.handshake) == ["Handshake completed with \(peer)"])

        // A reconnect drops the session on purpose: no flicker, and the quick
        // re-handshake is not news.
        #expect(await harness.reconnect() == .ok)
        #expect(await harness.health() == .healthy)
        harness.clock.advance(5)
        fake_set_peer(1, 0, 1)
        await harness.session.tick()
        #expect(await harness.health() == .healthy)

        // Sleep and wake on an unchanged interface: suspend, resume, then one rebind.
        await harness.session.sleep()
        await harness.session.wake()
        #expect(Fake.calls == "BSR")
        #expect(await harness.health() == .healthy)
        await harness.session.handlePathChange()
        #expect(Fake.calls == "BSRB")
        harness.clock.advance(5)
        fake_set_peer(1, 0, 1)
        await harness.session.tick()
        #expect(await harness.health() == .healthy)
        #expect(harness.events(.handshake).count == 1)

        // A real outage: held as healthy for the 15 s settle window, then stale.
        // The handshake age keeps counting, as the engine's does.
        _ = await harness.reconnect()
        #expect(await harness.health() == .healthy)
        harness.clock.advance(10)
        fake_set_peer(0, 1, 11)
        await harness.session.tick()
        #expect(await harness.health() == .healthy)
        harness.clock.advance(6)
        fake_set_peer(0, 1, 17)
        await harness.session.tick()
        #expect(await harness.health() == .stale)
        harness.clock.advance(9)
        fake_set_peer(1, 0, 1)
        await harness.session.tick()
        #expect(await harness.health() == .healthy)
        #expect(harness.events(.handshake).last == "Handshake re-established with \(peer) after 25 s")
        #expect(harness.events(.handshake).count == 2)

        await harness.session.stop(reason: "test")
        #expect(fake_stops() == 1)
        #expect(fake_misuse() == 0)
    }

    @Test func closedInterfaceCancelsOnce() async throws {
        let harness = Harness()
        fake_set_peer(1, 0, 1)
        try await harness.start(Sample.config(keepalive: true))
        fake_set_tun_closed(1)
        for _ in 0..<3 { await harness.session.tick() }
        #expect(harness.events(.error) == ["The tunnel's network interface was closed by the system."])
        await harness.session.stop(reason: "test")
    }

    @Test func engineWithoutStatisticsCancelsOnce() async throws {
        let harness = Harness()
        try await harness.start(Sample.config(keepalive: true))
        fake_set_null_stats(100)
        await harness.session.tick()
        await harness.session.tick()
        #expect(harness.events(.error).isEmpty)
        for _ in 0..<4 { await harness.session.tick() }
        #expect(harness.events(.error) == ["The WireGuard engine stopped unexpectedly."])
        await harness.session.stop(reason: "test")
    }

    @Test func secondSessionInTheSameProcess() async throws {
        for _ in 0..<2 {
            let harness = Harness()
            fake_set_peer(1, 0, 1)
            try await harness.start(Sample.config(keepalive: true))
            await harness.session.tick()
            #expect(await harness.health() == .healthy)
            #expect(harness.events(.started).count == 1)
            #expect(harness.events(.handshake).count == 1)
            await harness.session.stop(reason: "test")
        }
        #expect(fake_starts() == 2)
        #expect(fake_stops() == 2)
        #expect(fake_misuse() == 0)
        // The process-wide log sink is installed once, however many sessions run.
        #expect(fake_logger_installs() == 1)
    }

    // MARK: The first network path

    @Test func stopWhileWaitingForTheFirstPathCancelsTheStart() async throws {
        let harness = Harness(pathKnown: false)
        let session = harness.session
        let hooks = ProviderHooks(provider: harness.provider)
        let text = Sample.config()
        let prepare = Task { try await session.prepare(wgQuick: text, name: "test", hooks: hooks) }
        // Not answering yet means prepare has not reached its wait.
        while case .failure = await session.status() { await Task.yield() }

        await session.stop(reason: "test")
        await #expect(throws: TunnelError.self) { try await prepare.value }
        #expect(fake_starts() == 0)
    }

    @Test func startGoesOnUnboundWhenNoPathArrives() async throws {
        let harness = Harness(pathKnown: false, firstSleepReturns: true)
        try await harness.start(Sample.config())
        #expect(fake_starts() == 1)
        #expect(fake_bind_index() == 0)
        await harness.session.stop(reason: "test")
    }

    @Test func liveEnvironmentStartsAndStops() async throws {
        // The real clock, path monitor and resolver; a literal endpoint, so no DNS.
        let session = TunnelSession(events: EventLog())
        let provider = NEPacketTunnelProvider()
        _ = try await session.prepare(wgQuick: Sample.config(keepalive: true), name: "test", hooks: ProviderHooks(provider: provider))
        try await session.start(tunFD: -1, interfaceName: "utun-test")
        guard case .status(let status) = await session.status() else {
            Issue.record("no status")
            return
        }
        #expect(status.engineVersion.hasPrefix("fake-engine"))
        #expect(await session.reconnect() == .ok)
        await session.reconnecting?.value
        await session.stop(reason: "test")
        #expect(fake_starts() == 1)
        #expect(fake_stops() == 1)
        #expect(fake_misuse() == 0)
    }

    // MARK: Network changes

    @Test func pathChangesReconfigureOrRebindNeverBoth() async throws {
        let harness = Harness()
        let other = TestNetwork.other
        fake_set_peer(1, 0, 1)
        try await harness.start(Sample.config(keepalive: true))

        func calls(after change: () async -> Void) async -> String {
            fake_clear_calls()
            await change()
            return Fake.calls
        }

        // Same interface, new network.
        #expect(await calls { await harness.changePath(TestNetwork.loopback, signature: "a") } == "B")
        #expect(fake_bind_index() == TestNetwork.loopbackIndex)
        // New interface: the reconfigure rebinds and handshakes by itself.
        #expect(await calls { await harness.changePath(other.name, signature: "b") } == "C")
        #expect(fake_bind_index() == other.index)
        // Taken without a socket: the engine retries the socket; still no rebind.
        fake_set_reconfigure_mode(1)
        #expect(await calls { await harness.changePath(TestNetwork.loopback, signature: "c") } == "C")
        #expect(fake_bind_index() == TestNetwork.loopbackIndex)
        // Refused: fall back to a rebind, and send the index again on the next change.
        fake_set_reconfigure_mode(2)
        #expect(await calls { await harness.changePath(other.name, signature: "d") } == "CB")
        #expect(fake_bind_index() == TestNetwork.loopbackIndex)
        fake_set_reconfigure_mode(0)
        #expect(await calls { await harness.changePath(other.name, signature: "e") } == "C")
        #expect(fake_bind_index() == other.index)

        // Network lost: nothing is sent, and above all not "no interface".
        #expect(await calls { await harness.changePath(nil, signature: "lost", satisfied: false) } == "")
        #expect(fake_bind_index() == other.index)
        #expect(await harness.health() == .waitingForNetwork)
        #expect(await calls {
            await harness.session.sleep()
            await harness.session.wake()
            await harness.session.handlePathChange()
        } == "SR")
        #expect(fake_bind_index() == other.index)
        // Back on the interface the engine is bound to.
        #expect(await calls { await harness.changePath(other.name, signature: "f") } == "B")
        #expect(harness.events(.networkChanged).count == 7)
        await harness.session.stop(reason: "test")
    }

    @Test func unresolvedNameIsRetriedAndApplied() async throws {
        let harness = Harness()
        let name = "vpn.example.test:51820"
        try await harness.start(Sample.config(endpoint: name, keepalive: true))
        #expect(harness.events(.warning) == ["Could not resolve \(name); will keep trying"])
        #expect(Fake.endpoint == "")
        #expect(await harness.health() == .waitingForNetwork)

        harness.resolver.answer(name, with: "192.0.2.9:51820")
        await harness.session.tick()
        #expect(Fake.calls == "C")
        #expect(Fake.endpoint == "192.0.2.9:51820")
        #expect(harness.events(.endpointChanged) == ["\(name) now resolves to 192.0.2.9:51820"])

        fake_set_peer(1, 0, 1)
        await harness.session.tick()
        #expect(await harness.health() == .healthy)
        await harness.session.stop(reason: "test")
    }

    // MARK: A slow engine

    @Test func blockedEngineHoldsUpNeitherMessagesNorStop() async throws {
        let harness = Harness()
        let real = ContinuousClock()
        fake_set_peer(1, 0, 1)
        try await harness.start(Sample.config(keepalive: true))
        await harness.session.tick()
        let callsBefore = fake_stats_calls()

        fake_block_stats()
        let session = harness.session
        let tick = Task { await session.tick() }
        while fake_stats_calls() == callsBefore { await Task.yield() }

        // Answered from the last sample instead of queueing behind the engine.
        var began = real.now
        #expect(await harness.health() == .healthy)
        #expect(real.now - began < .milliseconds(500))
        #expect(fake_stats_calls() == callsBefore + 1)

        // Stop gives the engine two seconds, then lets it finish in the background.
        began = real.now
        await session.stop(reason: "test")
        #expect(real.now - began < .seconds(3))
        #expect(fake_stops() == 0)

        fake_release_stats()
        await tick.value
        while fake_stops() == 0 { await Task.yield() }
        #expect(fake_stops() == 1)
        #expect(fake_misuse() == 0)
    }

    // MARK: Sleep and wake ordering

    @Test func lifecycleQueueKeepsSleepAndWakeInOrder() async throws {
        let harness = Harness()
        try await harness.start(Sample.config(keepalive: true))
        let session = harness.session
        let queue = LifecycleQueue()
        for _ in 0..<5 {
            queue.enqueue { await session.sleep() }
            queue.enqueue { await session.wake() }
        }
        queue.enqueue { await session.sleep() }
        await withCheckedContinuation { drained in
            queue.enqueue { drained.resume() }
        }
        #expect(Fake.calls == "SRSRSRSRSRS")
        await session.stop(reason: "test")
    }

    // MARK: Validation before anything is touched

    @Test func invalidConfigurationsNeverReachTheEngine() async {
        let rejected = [
            (Sample.config(address: nil), "has no Address"),
            ("hello", "line 1"),
        ]
        for (text, expected) in rejected {
            let harness = Harness()
            do {
                try await harness.prepare(text)
                Issue.record("accepted: \(expected)")
            } catch {
                #expect(TunnelError.nsError(from: error).localizedDescription.contains(expected))
            }
        }
        #expect(fake_starts() == 0)
        #expect(fake_stats_calls() == 0)
    }

    @Test func smallMTUIsAccepted() async throws {
        let harness = Harness()
        #expect(try await harness.prepare(Sample.config(interface: "MTU = 100")).mtu == 100)
        await harness.session.stop(reason: "test")
    }

    @Test func routedFamilyWithoutAddressIsAcceptedWithAWarning() async throws {
        let harness = Harness()
        let plan = try await harness.prepare(Sample.config(
            address: "10.0.0.2/32", allowed: "0.0.0.0/0, ::/0", interface: "DNS = 10.0.0.1"))
        #expect(harness.events(.warning).contains { $0.contains("has no IPv6 address") })

        let settings = NetworkSettings.build(plan: plan)
        #expect(settings.ipv4Settings?.includedRoutes?.count == 1)
        #expect(settings.ipv6Settings?.addresses == [])
        #expect(settings.ipv6Settings?.includedRoutes?.map(\.destinationAddress) == ["::"])
        #expect(settings.dnsSettings?.servers == ["10.0.0.1"])
        await harness.session.stop(reason: "test")
    }

    // MARK: Recovery, paths and requests

    @Test func idleTunnelSendingAgainIsNotStaleAtOnce() async throws {
        let harness = Harness()
        fake_set_peer(1, 0, 1)
        try await harness.start(Sample.config())
        await harness.session.tick()
        harness.clock.advance(600)
        fake_set_peer(0, 0, 600)
        await harness.session.tick()
        #expect(await harness.health() == .healthy)

        // Traffic again: a handshake is on its way. Its last one is long
        // past, but nothing was owed while the tunnel was idle.
        harness.clock.advance(5)
        fake_set_peer(0, 1, 605)
        await harness.session.tick()
        #expect(await harness.health() == .healthy)
        #expect(fake_rebinds() == 0)
        // Unanswered past the settle window: stale; recovery waits for the stale period.
        harness.clock.advance(15)
        await harness.session.tick()
        #expect(await harness.health() == .stale)
        harness.clock.advance(150)
        await harness.session.tick()
        #expect(fake_rebinds() == 0)
        harness.clock.advance(15)
        await harness.session.tick()
        #expect(fake_rebinds() == 1)
        await harness.session.stop(reason: "test")
    }

    @Test func aPeerThatStopsAnsweringIsRecoveredDespiteGiveUps() async throws {
        let harness = Harness()
        fake_set_peer(1, 0, 1)
        try await harness.start(Sample.config())
        await harness.session.tick()
        harness.clock.advance(600)
        fake_set_peer(0, 0, 600)
        await harness.session.tick()

        // Sparse traffic to a dead peer: the engine tries for a while, gives
        // up (idle again), and tries anew with the next packet.
        harness.clock.advance(5)
        fake_set_peer(0, 1, 605)
        await harness.session.tick()
        harness.clock.advance(95)
        await harness.session.tick()
        harness.clock.advance(5)
        fake_set_peer(0, 0, 705)
        await harness.session.tick()
        harness.clock.advance(80)
        fake_set_peer(0, 1, 785)
        await harness.session.tick()
        #expect(fake_rebinds() == 1)
        await harness.session.stop(reason: "test")
    }

    @Test func aStalledPeerGetsAFreshAnswerNotTheAddressInUse() async throws {
        let harness = Harness()
        let name = "vpn.example.test:51820"
        harness.resolver.answer(name, with: "192.0.2.9:51820")
        fake_set_peer(0, 1, -1)
        try await harness.start(Sample.config(endpoint: name, keepalive: true))

        // A network change keeps the address in use if DNS still lists it.
        await harness.changePath(TestNetwork.loopback, signature: "other")
        #expect(harness.resolver.lastKept == [name: "192.0.2.9:51820"])
        // A peer that stopped answering does not.
        let rebinds = fake_rebinds()
        harness.clock.advance(181)
        await harness.session.tick()
        #expect(fake_rebinds() == rebinds + 1)
        #expect(harness.resolver.lastKept.isEmpty)
        await harness.session.stop(reason: "test")
    }

    @Test func aPathArrivingAfterTheStartMovesTheEngineToIt() async throws {
        let harness = Harness(pathKnown: false, firstSleepReturns: true)
        try await harness.start(Sample.config())
        #expect(fake_bind_index() == 0)
        fake_clear_calls()

        await harness.changePath(TestNetwork.loopback, signature: "late")
        #expect(Fake.calls == "C")
        #expect(fake_bind_index() == TestNetwork.loopbackIndex)
        // The first path is a baseline, not a change of network.
        #expect(harness.events(.networkChanged).isEmpty)
        await harness.session.stop(reason: "test")
    }

    @Test func statusRequestsCountTowardsTheDeadEngineCheck() async throws {
        let harness = Harness()
        try await harness.start(Sample.config(keepalive: true))
        fake_set_null_stats(100)
        for _ in 0..<3 { _ = await harness.session.status() }
        #expect(harness.events(.error) == ["The WireGuard engine stopped unexpectedly."])
        await harness.session.stop(reason: "test")
    }

    @Test func reconnectIsAnsweredAtOnceAndNotStacked() async throws {
        let harness = Harness()
        fake_set_peer(1, 0, 1)
        try await harness.start(Sample.config(keepalive: true))
        fake_block_stats()
        let session = harness.session
        // Holds the engine queue, so the reconnect's rebind waits behind it.
        let tick = Task { await session.tick() }
        while fake_stats_calls() == 0 { await Task.yield() }

        #expect(await session.reconnect() == .ok)
        #expect(await session.reconnect() == .ok)
        fake_release_stats()
        await tick.value
        await session.reconnecting?.value
        #expect(fake_rebinds() == 1)
        #expect(harness.events(.reconnect).count == 1)
        await session.stop(reason: "test")
    }

    /// The interfaces the start's lookups were scoped to, and the address the engine was given.
    private func startLookups(blocking: Bool, answering answer: String?) async throws -> (asked: Set<String>, endpoint: String) {
        let name = "vpn.example.test:51820"
        let asked = OSAllocatedUnfairLock(initialState: Set<String>())
        let session = TunnelSession(events: EventLog(), environment: SessionEnvironment(
            now: { ContinuousClock().now },
            sleep: { _ in try? await Task.sleep(for: .seconds(3600)) },
            paths: { AsyncStream { $0.yield(TestNetwork.path(TestNetwork.loopback, signature: "baseline")) } },
            resolve: { _, _, _, interface in
                let scope = interface ?? "default"
                asked.withLock { _ = $0.insert(scope) }
                return scope == answer ? [name: "192.0.2.9:51820"] : [:]
            }))
        let provider = NEPacketTunnelProvider()
        _ = try await session.prepare(wgQuick: Sample.config(endpoint: name, keepalive: true), name: "t",
                                      hooks: ProviderHooks(provider: provider), blocking: blocking)
        try await session.start(tunFD: -1, interfaceName: "utun-test")
        let endpoint = Fake.endpoint
        await session.stop(reason: "test")
        return (asked.withLock { $0 }, endpoint)
    }

    @Test func aBlockingTunnelLooksItsEndpointUpBothWays() async throws {
        for scope in ["default", TestNetwork.loopback] {
            let result = try await startLookups(blocking: true, answering: scope)
            #expect(result.asked == ["default", TestNetwork.loopback])
            #expect(result.endpoint == "192.0.2.9:51820")
        }
        #expect(try await startLookups(blocking: false, answering: "default").asked == ["default"])
    }

    @Test func aReconnectDuringALookupStillGetsAFreshAnswer() async throws {
        let name = "vpn.example.test:51820"
        let kept = OSAllocatedUnfairLock(initialState: [[String: String]]())
        let gate = OSAllocatedUnfairLock(initialState: false)
        let session = TunnelSession(events: EventLog(), environment: SessionEnvironment(
            now: { ContinuousClock().now },
            sleep: { _ in try? await Task.sleep(for: .seconds(3600)) },
            paths: { AsyncStream { $0.yield(TestNetwork.path(TestNetwork.loopback, signature: "baseline")) } },
            resolve: { _, _, current, _ in
                let call = kept.withLock { $0.append(current); return $0.count }
                while call == 2 && !gate.withLock({ $0 }) { await Task.yield() }
                return [name: "192.0.2.9:51820"]
            }))
        let provider = NEPacketTunnelProvider()
        _ = try await session.prepare(wgQuick: Sample.config(endpoint: name, keepalive: true), name: "t", hooks: ProviderHooks(provider: provider))
        try await session.start(tunFD: -1, interfaceName: "utun-test")
        await session.pathUpdated(TestNetwork.path(TestNetwork.loopback, signature: "other"))
        let change = Task { await session.handlePathChange() }
        while kept.withLock({ $0.count }) < 2 { await Task.yield() }
        _ = await session.reconnect()
        await session.reconnecting?.value
        gate.withLock { $0 = true }
        await change.value
        #expect(kept.withLock { $0.count } == 3)
        #expect(kept.withLock { $0.last } == [:])
        await session.stop(reason: "test")
    }
}
