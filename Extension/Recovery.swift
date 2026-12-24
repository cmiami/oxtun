import Foundation
import Network
import NetworkExtension
import OxtunKit

/// Retry delays for endpoint re-resolution: 5 s doubling to 2 min, with jitter
/// so several tunnels (or machines) do not hammer DNS in step.
struct Backoff: Sendable {
    static let initial: Double = 5
    static let maximum: Double = 120

    private var current = Backoff.initial
    /// When the next step may run; nil before the first.
    private var due: ContinuousClock.Instant?

    /// The delay to the next step, or nil while this one is not due yet.
    mutating func step(at now: ContinuousClock.Instant) -> Duration? {
        if let due, now < due { return nil }
        let delay = next()
        due = now + delay
        return delay
    }

    /// The next delay; advances the sequence.
    mutating func next() -> Duration {
        let base = current
        current = min(current * 2, Self.maximum)
        let jittered = min(base * Double.random(in: 0.8...1.2), Self.maximum)
        return .milliseconds(Int64(jittered * 1000))
    }
}

/// What a session takes from the world around it: time, the network path and
/// DNS. The extension runs on `live`.
struct SessionEnvironment: Sendable {
    var now: @Sendable () -> ContinuousClock.Instant
    /// Returns early when the calling task is cancelled.
    var sleep: @Sendable (Duration) async -> Void
    /// Path updates, the current path first. Ending the stream's consumer stops the source.
    var paths: @Sendable () -> AsyncStream<PathSnapshot>
    var resolve: @Sendable (_ endpoints: [Endpoint], _ timeout: TimeInterval, _ current: [String: String],
                            _ interface: String?) async -> [String: String]

    static let live = SessionEnvironment(
        now: { ContinuousClock().now },
        sleep: { try? await Task.sleep(for: $0) },
        paths: {
            AsyncStream { continuation in
                let monitor = NWPathMonitor()
                monitor.pathUpdateHandler = { continuation.yield(PathSnapshot($0)) }
                continuation.onTermination = { _ in monitor.cancel() }
                monitor.start(queue: .global(qos: .utility))
            }
        },
        resolve: { await EndpointResolver.resolve($0, timeout: $1, current: $2, interface: $3) })
}

/// The Sendable part of an NWPath that recovery cares about.
struct PathSnapshot: Sendable, Equatable {
    var satisfied: Bool
    /// Changes when the physical network does. Tunnel interfaces are left out:
    /// applying our own settings must not look like a network change.
    var signature: String
    var summary: String
    /// Preferred physical interface, used to scope endpoint DNS past the tunnel.
    var physicalInterface: String?
}

extension PathSnapshot {
    init(_ path: Network.NWPath) {
        satisfied = path.status == .satisfied
        let physical = path.availableInterfaces.filter {
            switch $0.type {
            case .wifi, .wiredEthernet, .cellular: return true
            default: return false
            }
        }
        physicalInterface = path.status == .satisfied ? physical.first?.name : nil
        let interfaces = physical.map { "\($0.name)" }
        let gateways = path.gateways.map { "\($0)" }
        signature = "\(path.status)|\(interfaces.joined(separator: ","))|\(gateways.joined(separator: ","))"
        if !satisfied {
            summary = "no usable network"
        } else if let first = physical.first {
            summary = "\(first.name) (\(Self.describe(first.type)))"
        } else {
            summary = "network available"
        }
    }

    private static func describe(_ type: NWInterface.InterfaceType) -> String {
        switch type {
        case .wifi: return "Wi-Fi"
        case .wiredEthernet: return "Ethernet"
        case .cellular: return "cellular"
        default: return "other"
        }
    }
}

/// The actor's only way back to the (non-Sendable) provider object.
/// `reasserting` and `cancelTunnelWithError` are safe to use from any thread.
final class ProviderHooks: @unchecked Sendable {
    private weak var provider: NEPacketTunnelProvider?

    init(provider: NEPacketTunnelProvider) {
        self.provider = provider
    }

    /// Builds and applies the network settings. The settings object is
    /// created here because it is not Sendable.
    func applySettings(plan: NetworkPlan) async throws {
        guard let provider else { throw TunnelError.cancelled }
        let settings = NetworkSettings.build(plan: plan)
        Log.provider.info("applying settings: \(plan.ipv4Routes.count, privacy: .public) IPv4 and \(plan.ipv6Routes.count, privacy: .public) IPv6 route(s), \(plan.dnsServers.count, privacy: .public) DNS server(s), encrypted DNS \(plan.encryptedDNS != nil, privacy: .public), match domains \(plan.dnsMatchDomains.count, privacy: .public), MTU \(plan.mtu, privacy: .public)")
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            provider.setTunnelNetworkSettings(settings) { error in
                if let error {
                    continuation.resume(throwing: TunnelError.settingsRejected(error.localizedDescription))
                } else {
                    continuation.resume()
                }
            }
        }
    }

    func setReasserting(_ value: Bool) {
        provider?.reasserting = value
    }

    func cancelTunnel(_ error: NSError) {
        provider?.cancelTunnelWithError(error)
    }
}
