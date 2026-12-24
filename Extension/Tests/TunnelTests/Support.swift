import FakeEngine
import Foundation
import NetworkExtension
import OxtunKit
import os
@testable import OxtunTunnelCore

/// Time that only moves when a test says so.
final class TestClock: Sendable {
    private let base = ContinuousClock().now
    private let offset = OSAllocatedUnfairLock(initialState: Duration.zero)

    var now: ContinuousClock.Instant { base + offset.withLock { $0 } }

    func advance(_ seconds: Int64) {
        offset.withLock { $0 += .seconds(seconds) }
    }
}

/// DNS answers by endpoint ("host:port"); a name without an entry does not resolve.
final class TestResolver: Sendable {
    private let answers = OSAllocatedUnfairLock(initialState: [String: String]())
    private let kept = OSAllocatedUnfairLock(initialState: [String: String]())

    func answer(_ name: String, with literal: String) {
        answers.withLock { $0[name] = literal }
    }

    /// The addresses in use the last lookup was asked to keep.
    var lastKept: [String: String] { kept.withLock { $0 } }

    func resolve(_ endpoints: [Endpoint], keeping current: [String: String]) -> [String: String] {
        kept.withLock { $0 = current }
        let table = answers.withLock { $0 }
        return table.filter { name, _ in endpoints.contains { $0.description == name } }
    }
}

enum TestNetwork {
    static let loopback = "lo0"
    static let loopbackIndex = Int32(if_nametoindex(loopback))

    /// Some second interface of this machine, to move the tunnel to.
    static let other: (name: String, index: Int32) = {
        guard let list = if_nameindex() else { preconditionFailure("no interface list") }
        defer { if_freenameindex(list) }
        var entry = list
        while entry.pointee.if_index != 0 {
            let name = String(cString: entry.pointee.if_name)
            if name != loopback { return (name, Int32(entry.pointee.if_index)) }
            entry += 1
        }
        preconditionFailure("this machine has only a loopback interface")
    }()

    static func path(_ interface: String?, signature: String, satisfied: Bool = true) -> PathSnapshot {
        PathSnapshot(satisfied: satisfied, signature: signature, summary: interface ?? "no usable network",
                     physicalInterface: interface)
    }
}

/// A session on the fake engine with time, the network path and DNS under the test's control.
/// Nothing here sleeps: the tick and the debounced path handling are run by the test.
struct Harness {
    let clock = TestClock()
    let resolver = TestResolver()
    let provider = NEPacketTunnelProvider()
    let log = EventLog()
    let session: TunnelSession

    /// `pathKnown` false leaves the session without any path update;
    /// `firstSleepReturns` lets the first wait (the one for that update) run out.
    init(pathKnown: Bool = true, firstSleepReturns: Bool = false) {
        let clock = self.clock
        let resolver = self.resolver
        let skipSleep = OSAllocatedUnfairLock(initialState: firstSleepReturns)
        session = TunnelSession(events: log, environment: SessionEnvironment(
            now: { clock.now },
            sleep: { _ in
                let skip = skipSleep.withLock { skip in
                    defer { skip = false }
                    return skip
                }
                // Otherwise parks until the task is cancelled.
                if !skip { try? await Task.sleep(for: .seconds(3600)) }
            },
            paths: {
                AsyncStream { updates in
                    if pathKnown { updates.yield(TestNetwork.path(TestNetwork.loopback, signature: "baseline")) }
                }
            },
            resolve: { endpoints, _, current, _ in resolver.resolve(endpoints, keeping: current) }))
    }

    @discardableResult
    func prepare(_ text: String) async throws -> NetworkPlan {
        try await session.prepare(wgQuick: text, name: "test", hooks: ProviderHooks(provider: provider))
    }

    func start(_ text: String) async throws {
        try await prepare(text)
        try await session.start(tunFD: -1, interfaceName: "utun-test")
        await session.startWasReported()
    }

    /// Health as the app would see it; this polls the engine like a tick does.
    func health() async -> TunnelHealth? {
        if case .status(let status) = await session.status() { return status.health }
        return nil
    }

    func events(_ kind: TunnelEvent.Kind) -> [String] {
        log.events().filter { $0.kind == kind }.map(\.message)
    }

    /// A reconnect, run to its end.
    func reconnect() async -> ProviderResponse {
        let response = await session.reconnect()
        await session.reconnecting?.value
        return response
    }

    /// A path update followed by the handling the debounce would run.
    func changePath(_ interface: String?, signature: String, satisfied: Bool = true) async {
        await session.pathUpdated(TestNetwork.path(interface, signature: signature, satisfied: satisfied))
        await session.handlePathChange()
    }
}

enum Fake {
    static var calls: String { take(fake_copy_calls()) }
    static var endpoint: String { take(fake_copy_endpoint()) }
    static var privateKey: String { take(fake_copy_private_key()) }

    private static func take(_ pointer: UnsafeMutablePointer<CChar>?) -> String {
        guard let pointer else { return "" }
        defer { free(pointer) }
        return String(cString: pointer)
    }
}

enum Sample {
    /// wg-quick text with fresh keys and one peer.
    static func config(address: String? = "10.0.0.2/24", endpoint: String? = "192.0.2.1:51820",
                       allowed: String = "10.9.0.0/16", keepalive: Bool = false, interface extra: String = "") -> String {
        var lines = ["[Interface]", "PrivateKey = \(WGKey.generatePrivate().base64)"]
        if let address { lines.append("Address = \(address)") }
        if !extra.isEmpty { lines.append(extra) }
        lines += ["[Peer]", "PublicKey = \(WGKey.generatePrivate().publicKey.base64)", "AllowedIPs = \(allowed)"]
        if let endpoint { lines.append("Endpoint = \(endpoint)") }
        if keepalive { lines.append("PersistentKeepalive = 25") }
        return lines.joined(separator: "\n") + "\n"
    }
}
