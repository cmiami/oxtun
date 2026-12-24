import CryptoKit
import Foundation
@preconcurrency import NetworkExtension
import OxtunKit

/// The real backend: one NETunnelProviderManager per tunnel.
@MainActor
final class NetworkExtensionBackend: TunnelBackend {
    var onStateChange: ((UUID, TunnelSummary.State) -> Void)?
    var onConfigurationsChanged: (() -> Void)?
    /// Called when a tunnel is saved; starts installing the system extension without waiting for it.
    var extensionWillBeNeeded: () -> Void = {}
    /// Awaited before a tunnel starts; returns once the system extension is active.
    var ensureExtensionReady: (_ wait: Bool) async throws -> Void = { _ in }

    private var managers: [UUID: NETunnelProviderManager] = [:]
    private var lastStates: [UUID: TunnelSummary.State] = [:]
    /// Configurations installed by a profile. They are never saved or removed from here.
    private var profileInstalled: Set<UUID> = []
    private var observers: [NSObjectProtocol] = []
    private let defaults = UserDefaults.standard
    /// Our own saves also post NEVPNConfigurationChange; ignore those.
    private var savesInFlight = 0
    /// Counts saves begun, so a load that overlapped one is not taken for the whole list.
    private var savesBegun = 0
    /// The tunnels found by the last load; nil before the first, and when a save overlapped it.
    private var listing: TunnelListing?

    init() {
        let center = NotificationCenter.default
        // The notification object is not Sendable, so re-read every manager instead of using it.
        observers.append(center.addObserver(forName: .NEVPNStatusDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.publishStates() }
        })
        observers.append(center.addObserver(forName: .NEVPNConfigurationChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.savesInFlight == 0 else { return }
                self.onConfigurationsChanged?()
            }
        })
    }

    // MARK: Preferences (non-secret, per tunnel)

    private func preferencesKey(_ id: UUID) -> String { "tunnelPreferences.\(id.uuidString)" }

    private func loadPreferences(_ id: UUID) -> TunnelPreferences {
        guard let data = defaults.data(forKey: preferencesKey(id)),
              let value = try? JSONDecoder().decode(TunnelPreferences.self, from: data) else { return TunnelPreferences() }
        return value
    }

    private func storePreferences(_ preferences: TunnelPreferences, for id: UUID) {
        defaults.set(try? JSONEncoder().encode(preferences), forKey: preferencesKey(id))
    }

    // MARK: TunnelBackend

    func loadAll() async throws -> [BackendTunnel] {
        let savesBefore = savesBegun
        let listedAt = Date()
        // Configurations are delivered secrets, so only those of this app's own extension count.
        let loaded = try await NETunnelProviderManager.loadAllFromPreferences().filter {
            ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == OxtunIdentifiers.extensionBundleID
        }
        // Built apart and kept only once complete: what is missing here counts as removed (see eraseRemovedTunnels).
        var managers: [UUID: NETunnelProviderManager] = [:]
        var profileInstalled: Set<UUID> = []
        var result: [BackendTunnel] = []
        var seen: [String: Int] = [:]
        // How many profile payloads carry each name; a shared name needs the text to tell them apart.
        var shared: [String: Int] = [:]
        for manager in loaded {
            guard let proto = manager.protocolConfiguration as? NETunnelProviderProtocol,
                  Self.payloadText(proto) != nil else { continue }
            shared["\(proto.providerBundleIdentifier ?? "")\n\(manager.localizedDescription ?? "")", default: 0] += 1
        }
        for manager in loaded {
            guard let proto = manager.protocolConfiguration as? NETunnelProviderProtocol else { continue }
            let name = manager.localizedDescription ?? String(localized: "Tunnel", comment: "Shortcuts app: the name of the tunnel type and of the tunnel parameter. Also the name of a tunnel that has none.")
            let state = Self.map(manager.connection.status)

            // The app keeps only a tunnel ID in the VPN configuration, never the text. A configuration
            // that carries the text came from a profile's VPN payload (its VendorConfig), whatever else it
            // carries: the app never writes to it.
            if let text = Self.payloadText(proto) {
                // The name alone identifies a payload, so its ID survives a change of text. Payloads that
                // share a name are told apart by their text, whatever order they load in; the ordinal
                // only separates exact copies.
                let key = "\(proto.providerBundleIdentifier ?? "")\n\(name)"
                let isShared = shared["\(proto.providerBundleIdentifier ?? "")\n\(manager.localizedDescription ?? "")", default: 0] > 1
                let distinguishing = isShared ? text : ""
                let ordinal = seen[key + "\n" + distinguishing, default: 0]
                seen[key + "\n" + distinguishing] = ordinal + 1
                let id = Self.stableID(key: key, text: distinguishing, ordinal: ordinal)
                guard managers[id] == nil else { continue }
                managers[id] = manager
                profileInstalled.insert(id)
                lastStates[id] = state
                var preferences = TunnelPreferences()
                preferences.onDemand = manager.isOnDemandEnabled
                result.append(BackendTunnel(id: id, name: name, wgQuick: text, preferences: preferences, state: state, isProfileInstalled: true))
                continue
            }
            guard let idString = proto.providerConfiguration?[OxtunIdentifiers.providerConfigTunnelIDKey] as? String,
                  let id = UUID(uuidString: idString), managers[id] == nil else { continue }
            managers[id] = manager
            lastStates[id] = state
            result.append(BackendTunnel(id: id, name: name, wgQuick: try KeychainStore.read(id) ?? "", preferences: loadPreferences(id), state: state))
        }
        self.managers = managers
        self.profileInstalled = profileInstalled
        // A profile's tunnel can connect on demand before the user does anything.
        if !profileInstalled.isEmpty { extensionWillBeNeeded() }
        lastStates = lastStates.filter { managers[$0.key] != nil }
        // From all configurations, shown or not: the extension deletes the copy of any tunnel missing here.
        let listed = loaded.compactMap {
            (($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration?[OxtunIdentifiers.providerConfigTunnelIDKey] as? String)
                .flatMap(UUID.init(uuidString:))
        }
        listing = savesBegun == savesBefore ? TunnelListing(tunnelIDs: Set(listed), listedAt: listedAt) : nil
        Task { await eraseRemovedTunnels() }
        return result.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func save(id: UUID, name: String, wgQuick: String, preferences: TunnelPreferences) async throws {
        guard !profileInstalled.contains(id) else { throw BackendError.managed }
        let manager = managers[id] ?? NETunnelProviderManager()
        let proto = (manager.protocolConfiguration as? NETunnelProviderProtocol) ?? NETunnelProviderProtocol()
        proto.providerBundleIdentifier = OxtunIdentifiers.extensionBundleID
        // macOS keeps VPN configurations in a file every user can read, so only the ID goes there: no
        // endpoint as the server System Settings shows, and trusted networks only while on-demand needs them.
        // The text reaches the extension as a start option (see start).
        proto.serverAddress = "WireGuard"
        proto.providerConfiguration = [OxtunIdentifiers.providerConfigTunnelIDKey: id.uuidString]
        manager.protocolConfiguration = proto
        manager.localizedDescription = name
        manager.isEnabled = true
        manager.onDemandRules = preferences.onDemand ? Self.onDemandRules(for: preferences) : nil

        // Keychain first: if it fails nothing else has changed.
        let previous = try KeychainStore.read(id)
        // On-demand may only be on while the extension holds this text: otherwise macOS could start the
        // tunnel with the previous one. A running tunnel with unchanged text has it; in every other
        // case on-demand stays off until handOver has delivered the text.
        let status = manager.connection.status
        let running = status == .connected || status == .connecting || status == .reasserting
        manager.isOnDemandEnabled = preferences.onDemand && previous == wgQuick && running
        // From the Keychain write on: until the configuration is saved, the item has none.
        savesInFlight += 1
        savesBegun += 1
        defer { savesInFlight -= 1 }
        try KeychainStore.write(wgQuick, for: id, label: name)
        extensionWillBeNeeded()
        do {
            try await Self.callback { manager.saveToPreferences(completionHandler: $0) }
        } catch {
            // Undo the Keychain write and drop the unsaved edits, so a failed save changes nothing.
            if let previous { try? KeychainStore.write(previous, for: id, label: name) } else { try? KeychainStore.delete(id) }
            if managers[id] != nil { try? await Self.callback { manager.loadFromPreferences(completionHandler: $0) } }
            throw error
        }
        managers[id] = manager
        // A saved manager must be reloaded before its connection can be started.
        try await Self.callback { manager.loadFromPreferences(completionHandler: $0) }
        storePreferences(preferences, for: id)
    }

    func remove(id: UUID) async throws {
        guard !profileInstalled.contains(id) else { throw BackendError.managed }
        guard let manager = managers[id] else { throw BackendError.tunnelNotFound }
        // While any tunnel is coming up or going down the extension cannot be reached (see deliver).
        for _ in 0..<30 where !(Self.isDown(manager) && managers.values.allSatisfy { Self.isDown($0) || Self.isUp($0) }) {
            try? await Task.sleep(for: .milliseconds(100))
        }
        // The extension's copy goes first, while this tunnel's configuration can still carry the request.
        // If it cannot be reached, the copy goes with the next listing it is sent, which lacks this tunnel.
        try? await deliver(nil, for: id, through: manager)
        // The Keychain item goes before the configuration: a tunnel whose item could not be deleted
        // stays listed, so it can be deleted again, instead of leaving its key behind unseen.
        try KeychainStore.delete(id)
        savesInFlight += 1
        defer { savesInFlight -= 1 }
        try await Self.callback { manager.removeFromPreferences(completionHandler: $0) }
        managers[id] = nil
        lastStates[id] = nil
        defaults.removeObject(forKey: preferencesKey(id))
    }

    func prepareToStart(waitForSetup: Bool) async throws {
        try await ensureExtensionReady(waitForSetup)
    }

    func start(id: UUID) async throws {
        guard let manager = managers[id] else { throw BackendError.tunnelNotFound }
        guard !profileInstalled.contains(id) else {
            // The profile's configuration already carries its text.
            try manager.connection.startVPNTunnel()
            return
        }
        guard let text = try KeychainStore.read(id) else { throw BackendError.configurationUnreadable }
        if !manager.isEnabled {
            manager.isEnabled = true
            try await persist(manager)
        }
        // A manual stop turns on-demand off (see stop); a start brings the user's choice back.
        // Failing that the tunnel still connects, without on-demand.
        if manager.isOnDemandEnabled != loadPreferences(id).onDemand {
            try? await handOver(id: id, waitForSetup: false)
        }
        // Options travel to the extension in memory. It keeps its own copy for starts the system makes
        // (on demand, System Settings).
        try manager.connection.startVPNTunnel(options: listingOption.merging([OxtunIdentifiers.wgQuickConfigKey: text as NSString]) { $1 })
    }

    func handOver(id: UUID, waitForSetup: Bool) async throws {
        guard let manager = managers[id], !profileInstalled.contains(id) else { return }
        let wanted = loadPreferences(id).onDemand
        let status = manager.connection.status
        // A running tunnel was started by the app with this text; a stopped one is given it now.
        if status == .disconnected || status == .invalid {
            try await ensureExtensionReady(waitForSetup)
            guard let text = try KeychainStore.read(id) else { throw BackendError.configurationUnreadable }
            do {
                try await deliver(text, for: id, through: manager)
            } catch let error as BackendError {
                throw error
            } catch {
                throw BackendError.handOverFailed
            }
        } else if status != .connected && status != .reasserting {
            // Coming up or going down: what the extension holds cannot be known yet.
            throw BackendError.handOverFailed
        }
        if manager.isOnDemandEnabled != wanted {
            manager.isOnDemandEnabled = wanted
            try await persist(manager)
        }
    }

    /// The wg-quick text of a profile's VPN payload. A profile may carry it as a string or as UTF-8 data.
    private static func payloadText(_ proto: NETunnelProviderProtocol) -> String? {
        switch proto.providerConfiguration?[ManagedVPNPayloadKey.wgQuick] {
        case let text as String: text
        case let data as Data: String(data: data, encoding: .utf8)
        default: nil
        }
    }

    private static func isDown(_ manager: NETunnelProviderManager) -> Bool {
        manager.connection.status == .disconnected || manager.connection.status == .invalid
    }

    private static func isUp(_ manager: NETunnelProviderManager) -> Bool {
        manager.connection.status == .connected || manager.connection.status == .reasserting
    }

    /// A tunnel connected now, whose extension can take a store request.
    private var connectedTunnel: UUID? {
        managers.first { $0.value.connection.status == .connected || $0.value.connection.status == .reasserting }?.key
    }

    /// Updates the extension's own store without connecting anything: `text` becomes the copy for
    /// `id`, or with no text that copy is deleted.
    private func deliver(_ text: String?, for id: UUID, through manager: NETunnelProviderManager) async throws {
        // While a tunnel is connected macOS will not start a second one beside it, and starting
        // another would take the connected one down: the running extension is asked instead.
        if let running = connectedTunnel {
            guard try await send(.store(tunnelID: id.uuidString, wgQuick: text), to: running) == .ok else { throw BackendError.handOverFailed }
            return
        }
        // One coming up or going down can take neither a message nor a start.
        guard managers.values.allSatisfy({ $0.connection.status == .disconnected || $0.connection.status == .invalid }) else {
            throw BackendError.handOverFailed
        }
        try await storeOnlyStart(manager, text: text)
    }

    /// Tunnels whose VPN configuration is gone (removed in System Settings, or deleted while the extension
    /// could not be reached): a connected tunnel's extension drops their copies, then their Keychain items go.
    private func eraseRemovedTunnels() async {
        guard savesInFlight == 0, let listing, let running = connectedTunnel else { return }
        await RemovedTunnelSweep.run(
            listing: listing, stored: (try? KeychainStore.storedIDs()) ?? [],
            send: { try await self.send($0, to: running) },
            // A save that began meanwhile may be writing this very item; a newer load does its own sweep.
            mayForget: { self.savesInFlight == 0 && self.listing == listing && self.managers[$0] == nil },
            forget: { id in
                try? KeychainStore.delete(id)
                self.defaults.removeObject(forKey: self.preferencesKey(id))
            })
    }

    /// The last listing as a start option; empty when there is none to go by.
    private var listingOption: [String: NSObject] {
        guard let listing, let data = try? WireCodec.encode(listing) else { return [:] }
        return [OxtunIdentifiers.startOptionListingKey: data as NSData]
    }

    /// Starts the extension only to store `text`, or with no text to delete the stored copy. The extension
    /// ends the start itself, with an error that says the copy was stored, and no tunnel comes up.
    private func storeOnlyStart(_ manager: NETunnelProviderManager, text: String?) async throws {
        // On-demand stays off for the duration, so macOS cannot start the tunnel for real in between.
        if !manager.isEnabled || manager.isOnDemandEnabled {
            manager.isEnabled = true
            manager.isOnDemandEnabled = false
            try await persist(manager)
        }
        var options = listingOption
        options[OxtunIdentifiers.startOptionStoreOnlyKey] = true as NSNumber
        if let text { options[OxtunIdentifiers.wgQuickConfigKey] = text as NSString }
        // The last error may still be the success of an earlier hand-over; then only a start seen running counts.
        let earlierStored = await Self.endedAsStored(manager.connection)
        try manager.connection.startVPNTunnel(options: options)
        var wasActive = false
        for tick in 0..<200 {
            switch manager.connection.status {
            case .connected, .reasserting:
                // Only an extension that ignored the option gets this far.
                manager.connection.stopVPNTunnel()
                throw BackendError.handOverFailed
            case .disconnected, .invalid:
                // Usually seen going up and coming down; a very quick start may never show as up.
                if wasActive || (tick >= 30 && !earlierStored) {
                    guard await Self.endedAsStored(manager.connection) else { throw BackendError.handOverFailed }
                    return
                }
            default:
                wasActive = true
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        manager.connection.stopVPNTunnel()
        throw BackendError.handOverFailed
    }

    func startFailure(id: UUID) async -> String? {
        guard let connection = managers[id]?.connection else { return nil }
        return await withCheckedContinuation { continuation in
            connection.fetchLastDisconnectError { error in
                // Only the extension's own errors explain a start; store-only starts are not starts.
                let storeOnly = [OxtunIdentifiers.storeOnlyCompletedErrorCode, OxtunIdentifiers.storeOnlyFailedErrorCode]
                guard let error = error as NSError?, error.domain == OxtunIdentifiers.extensionBundleID,
                      !storeOnly.contains(error.code) else { return continuation.resume(returning: nil) }
                continuation.resume(returning: error.localizedDescription)
            }
        }
    }

    private static func endedAsStored(_ connection: NEVPNConnection) async -> Bool {
        await withCheckedContinuation { continuation in
            connection.fetchLastDisconnectError { error in
                let error = error as NSError?
                continuation.resume(returning: error?.domain == OxtunIdentifiers.extensionBundleID && error?.code == OxtunIdentifiers.storeOnlyCompletedErrorCode)
            }
        }
    }

    func suspendUserTunnels() async {
        for (id, manager) in managers where !profileInstalled.contains(id) {
            if manager.isOnDemandEnabled || manager.isEnabled {
                // Off, but not removed: the tunnels come back when the Mac is no longer managed.
                manager.isOnDemandEnabled = false
                manager.isEnabled = false
                try? await persist(manager)
            }
            manager.connection.stopVPNTunnel()
        }
    }

    func stop(id: UUID) async throws {
        guard let manager = managers[id] else { throw BackendError.tunnelNotFound }
        // Otherwise on-demand would bring the tunnel straight back up. A profile's on-demand rules are the administrator's to keep.
        if manager.isOnDemandEnabled, !profileInstalled.contains(id) {
            manager.isOnDemandEnabled = false
            try await persist(manager)
        }
        manager.connection.stopVPNTunnel()
    }

    func send(_ request: ProviderRequest, to id: UUID) async throws -> ProviderResponse {
        guard let manager = managers[id] else { throw BackendError.tunnelNotFound }
        guard let session = manager.connection as? NETunnelProviderSession,
              session.status == .connected || session.status == .reasserting else { throw BackendError.notRunning }
        let payload = try WireCodec.encode(request)
        let gate = OneShot<Data?>()
        let reply: Data? = try await withCheckedThrowingContinuation { continuation in
            gate.arm(continuation)
            do {
                try session.sendProviderMessage(payload) { data in gate.resume(.success(data)) }
            } catch {
                gate.resume(.failure(error))
            }
        }
        guard let reply else { throw BackendError.timedOut }
        return try WireCodec.decode(ProviderResponse.self, from: reply)
    }

    // MARK: Helpers

    private func persist(_ manager: NETunnelProviderManager) async throws {
        savesInFlight += 1
        defer { savesInFlight -= 1 }
        try await Self.callback { manager.saveToPreferences(completionHandler: $0) }
        // A saved manager must be reloaded before its connection can be started.
        try await Self.callback { manager.loadFromPreferences(completionHandler: $0) }
    }

    private func publishStates() {
        for (id, manager) in managers {
            let state = Self.map(manager.connection.status)
            if lastStates[id] != state {
                lastStates[id] = state
                onStateChange?(id, state)
                // Starts made by macOS bring the extension no listing.
                if state == .connected { Task { await eraseRemovedTunnels() } }
            }
        }
    }

    /// Bridges NetworkExtension's completion handlers; the async variants would send the manager off the main actor.
    private static func callback(_ body: (@escaping @Sendable (Error?) -> Void) -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            body { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
    }

    /// Identity for a configuration the app must not write to: the same provider and name give the same ID.
    private static func stableID(key: String, text: String, ordinal: Int) -> UUID {
        let digest = Array(SHA256.hash(data: Data("\(key)\n\(ordinal)\n\(text)".utf8)))
        return UUID(uuid: (digest[0], digest[1], digest[2], digest[3], digest[4], digest[5], digest[6], digest[7],
                           digest[8], digest[9], digest[10], digest[11], digest[12], digest[13], digest[14], digest[15]))
    }

    static func map(_ status: NEVPNStatus) -> TunnelSummary.State {
        switch status {
        case .invalid: .invalid
        case .disconnected: .disconnected
        case .connecting: .connecting
        case .connected: .connected
        case .reasserting: .reasserting
        case .disconnecting: .disconnecting
        @unknown default: .invalid
        }
    }

    /// Rules are first-match-wins, so trusted networks must come before the connect rules.
    private static func onDemandRules(for preferences: TunnelPreferences) -> [NEOnDemandRule] {
        var rules: [NEOnDemandRule] = []
        if !preferences.trustedSSIDs.isEmpty {
            let trusted = NEOnDemandRuleDisconnect()
            trusted.interfaceTypeMatch = .wiFi
            trusted.ssidMatch = preferences.trustedSSIDs
            rules.append(trusted)
        }
        let wifi = NEOnDemandRuleConnect()
        wifi.interfaceTypeMatch = .wiFi
        rules.append(wifi)
        if preferences.onDemandEthernet {
            let ethernet = NEOnDemandRuleConnect()
            ethernet.interfaceTypeMatch = .ethernet
            rules.append(ethernet)
        } else {
            let ethernet = NEOnDemandRuleIgnore()
            ethernet.interfaceTypeMatch = .ethernet
            rules.append(ethernet)
        }
        return rules
    }
}

/// Resumes a continuation exactly once, whichever of reply, error or timeout comes first.
private final class OneShot<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?
    private var timeout: DispatchWorkItem?

    /// The reply handler never fires if the extension dies mid-request, so a timeout resumes instead.
    func arm(_ continuation: CheckedContinuation<Value, Error>) {
        let timeout = DispatchWorkItem { self.resume(.failure(BackendError.timedOut)) }
        lock.withLock {
            self.continuation = continuation
            self.timeout = timeout
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 3, execute: timeout)
    }

    func resume(_ result: Result<Value, Error>) {
        let (pending, timeout) = lock.withLock { () -> (CheckedContinuation<Value, Error>?, DispatchWorkItem?) in
            defer { continuation = nil; self.timeout = nil }
            return (continuation, self.timeout)
        }
        timeout?.cancel()
        pending?.resume(with: result)
    }
}
