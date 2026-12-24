import Foundation
import NetworkExtension
import os
import OxtunKit

/// Thin shell: NetworkExtension objects stay here, all state lives in `TunnelSession`.
///
/// No @objc(name): Info.plist names this class module-qualified
/// ("$(PRODUCT_MODULE_NAME).PacketTunnelProvider"), which is its runtime name.
final class PacketTunnelProvider: NEPacketTunnelProvider {
    /// Start, stop and app messages arrive on different threads.
    private let current = OSAllocatedUnfairLock<TunnelSession?>(initialState: nil)
    private let lifecycle = LifecycleQueue()
    /// This tunnel's timeline, from its first start on.
    private let events = EventLog()

    // Completion-handler form: the async override cannot take the non-Sendable
    // options dictionary under Swift 6. `OnceCompletion` keeps the exactly-once promise.
    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        Engine.installLogger()
        Log.provider.info("startTunnel (\(Engine.version, privacy: .public))")
        let done = Once(completionHandler)

        let tunnelProtocol = protocolConfiguration as? NETunnelProviderProtocol
        var store: ConfigStore?
        do {
            let standard = try ConfigStore.standard()
            Log.provider.info("configuration store: \(standard.directory.path, privacy: .public)")
            store = standard
        } catch {
            Log.provider.errorRedacted("configuration store unavailable: \(error.localizedDescription)")
        }
        let loaded: ConfigSource.Loaded
        switch ConfigSource.load(
            options: options, providerConfiguration: tunnelProtocol?.providerConfiguration,
            serverAddress: tunnelProtocol?.serverAddress, store: store, events: events) {
        case .start(let found):
            loaded = found
        case .storedOnly:
            // Ending the start with an error is the only way not to come up:
            // no settings were applied, so the system just reports disconnected.
            Log.provider.info("store-only start: configuration store updated, ending the start without a tunnel")
            done(TunnelError.storedOnly.nsError)
            return
        case .failed(let error):
            events.record(.error, error.message)
            done(error.nsError)
            return
        }
        let text = loaded.wgQuick
        let name = loaded.name
        let blocking = tunnelProtocol?.includeAllNetworks ?? false
        Log.provider.info("blocking: includeAllNetworks \(blocking, privacy: .public), enforceRoutes \(tunnelProtocol?.enforceRoutes ?? false, privacy: .public), excludeLocalNetworks \(tunnelProtocol?.excludeLocalNetworks ?? false, privacy: .public)")
        // Known as soon as the tunnel starts; identifies our utun among any others.
        let interfaceName = virtualInterface?.name

        let session = TunnelSession(events: events)
        let previous = current.withLock { slot -> TunnelSession? in
            defer { slot = session }
            return slot
        }
        let hooks = ProviderHooks(provider: self)
        let events = self.events
        let current = self.current

        Task {
            await previous?.stop(reason: "superseded")
            do {
                try await Self.start(session, wgQuick: text, name: name, interfaceName: interfaceName, hooks: hooks,
                                     blocking: blocking, events: events)
                done(nil)
                await session.startWasReported()
            } catch {
                let nsError = TunnelError.nsError(from: error)
                events.record(.error, "Tunnel failed to start: \(nsError.localizedDescription)")
                await session.stop(reason: "start failed")
                // Its configuration, private key included, need not wait for the next start.
                current.withLock { slot in
                    if slot === session { slot = nil }
                }
                done(nsError)
            }
        }
    }

    private static func start(_ session: TunnelSession, wgQuick: String, name: String, interfaceName: String?,
                              hooks: ProviderHooks, blocking: Bool, events: EventLog) async throws {
        let plan = try await session.prepare(wgQuick: wgQuick, name: name, hooks: hooks, blocking: blocking)
        try await hooks.applySettings(plan: plan)

        let scan = UtunDiscovery()
        let candidates = scan.interfaces.map { "\($0.name)(fd \($0.fileDescriptor))" }.joined(separator: ", ")
        Log.provider.info("utun: system reports \(interfaceName ?? "none", privacy: .public); open utun descriptors: [\(candidates, privacy: .public)]; \(scan.openDescriptors, privacy: .public) descriptors open in total")
        let utun = try scan.claim(named: interfaceName, events: events)
        defer { close(utun.fileDescriptor) }
        Log.provider.info("utun: using \(utun.name, privacy: .public) (our copy: fd \(utun.fileDescriptor, privacy: .public))")
        try await session.start(tunFD: utun.fileDescriptor, interfaceName: utun.name)
    }

    override func stopTunnel(with reason: NEProviderStopReason) async {
        Log.provider.info("stopTunnel reason \(reason.rawValue, privacy: .public)")
        let session = current.withLock { slot -> TunnelSession? in
            defer { slot = nil }
            return slot
        }
        await session?.stop(reason: Self.describe(reason))
        // Compare with the count logged at start to spot descriptor leaks across sessions.
        Log.provider.info("stopTunnel done; \(UtunDiscovery().openDescriptors, privacy: .public) descriptors open")
        if reason == .configurationRemoved {
            forgetStoredConfiguration()
        }
    }

    // Sleep and wake go through one queue so a quick wake/sleep pair reaches
    // the session in the order the system sent it. The completion-handler form
    // is used because an async override would start in its own unordered task.
    override func sleep(completionHandler: @escaping () -> Void) {
        let done = Once(completionHandler)
        guard let session = current.withLock({ $0 }) else {
            done(())
            return
        }
        lifecycle.enqueue {
            await session.sleep()
            done(())
        }
    }

    override func wake() {
        guard let session = current.withLock({ $0 }) else { return }
        lifecycle.enqueue {
            await session.wake()
        }
    }

    override func handleAppMessage(_ messageData: Data) async -> Data? {
        let response: ProviderResponse
        do {
            let session = current.withLock { $0 }
            switch try WireCodec.decode(ProviderRequest.self, from: messageData) {
            case .status:
                response = await session?.status() ?? .failure(TunnelError.notRunning.message)
            case .events:
                // Also answered between sessions, e.g. after a failed start.
                response = .events(events.events())
            case .reconnect:
                response = await session?.reconnect() ?? .failure(TunnelError.notRunning.message)
            case .store(let tunnelID, let wgQuick):
                // Only the files change; the running session is not involved.
                response = ConfigSource.store(tunnelID: tunnelID, wgQuick: wgQuick, store: try? ConfigStore.standard())
            case .prune(let listing):
                response = ConfigSource.prune(listing, store: try? ConfigStore.standard())
            }
        } catch {
            response = .failure("Unreadable request: \(error.localizedDescription)")
        }
        do {
            return try WireCodec.encode(response)
        } catch {
            Log.provider.errorRedacted("could not encode response: \(error.localizedDescription)")
            return nil
        }
    }

    /// The VPN configuration is gone, so its private key should not outlive it here.
    private func forgetStoredConfiguration() {
        let configuration = (protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration
        guard let idString = configuration?[OxtunIdentifiers.providerConfigTunnelIDKey] as? String,
              let tunnelID = UUID(uuidString: idString), let store = try? ConfigStore.standard() else { return }
        do {
            try store.erase(tunnelID: tunnelID)
            Log.provider.info("stored configuration removed with its VPN configuration")
        } catch {
            Log.provider.errorRedacted("stored configuration not removed: \(error.localizedDescription)")
        }
    }

    private static func describe(_ reason: NEProviderStopReason) -> String {
        switch reason {
        case .none: return "no reason given"
        case .userInitiated: return "stopped by user"
        case .providerFailed: return "provider failed"
        case .noNetworkAvailable: return "no network available"
        case .unrecoverableNetworkChange: return "unrecoverable network change"
        case .providerDisabled: return "provider disabled"
        case .authenticationCanceled: return "authentication cancelled"
        case .configurationFailed: return "configuration failed"
        case .idleTimeout: return "idle timeout"
        case .configurationDisabled: return "configuration disabled"
        case .configurationRemoved: return "configuration removed"
        case .superceded: return "superseded by another configuration"
        case .userLogout: return "user logged out"
        case .userSwitch: return "user switched"
        case .connectionFailed: return "connection failed"
        case .sleep: return "system sleep"
        case .appUpdate: return "app update"
        case .internalError: return "internal error"
        @unknown default: return "reason \(reason.rawValue)"
        }
    }
}

/// Wraps a NetworkExtension completion handler so it can cross into a task
/// and so a second call is a logged no-op instead of a crash in the framework.
final class Once<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: ((Value) -> Void)?

    init(_ handler: @escaping (Value) -> Void) {
        self.handler = handler
    }

    func callAsFunction(_ value: Value) {
        lock.lock()
        let handler = self.handler
        self.handler = nil
        lock.unlock()
        guard let handler else {
            Log.provider.fault("completion handler called twice")
            return
        }
        handler(value)
    }
}

/// Runs jobs one at a time, in the order they were enqueued.
final class LifecycleQueue: Sendable {
    private typealias Job = @Sendable () async -> Void

    private let continuation: AsyncStream<Job>.Continuation

    init() {
        let (stream, continuation) = AsyncStream.makeStream(of: Job.self)
        self.continuation = continuation
        Task {
            for await job in stream {
                await job()
            }
        }
    }

    deinit {
        continuation.finish()
    }

    func enqueue(_ job: @escaping @Sendable () async -> Void) {
        continuation.yield(job)
    }
}
