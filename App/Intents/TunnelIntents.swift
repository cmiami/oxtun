import AppIntents
import OxtunKit

struct TunnelEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Tunnel")
    static let defaultQuery = TunnelEntityQuery()

    var id: UUID
    var name: String
    var status: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", subtitle: "\(status)")
    }

    @MainActor
    init(_ tunnel: Tunnel) {
        id = tunnel.id
        name = tunnel.name
        status = tunnel.statusText
    }
}

struct TunnelEntityQuery: EntityStringQuery {
    @MainActor
    private func entities(where matches: (Tunnel) -> Bool) async -> [TunnelEntity] {
        let store = AppModel.shared.store
        await store.refreshPolicy()
        await store.ensureLoaded()
        return store.tunnels.filter(matches).map(TunnelEntity.init)
    }

    func entities(for identifiers: [UUID]) async throws -> [TunnelEntity] {
        await entities { identifiers.contains($0.id) }
    }

    func entities(matching string: String) async throws -> [TunnelEntity] {
        // Nothing contains the empty string, so nothing typed yet lists every tunnel.
        await entities { string.isEmpty || $0.name.localizedCaseInsensitiveContains(string) }
    }

    func suggestedEntities() async throws -> [TunnelEntity] {
        await entities { _ in true }
    }
}

enum TunnelIntentError: Error, CustomLocalizedStringResourceConvertible {
    case notFound
    case failed(String)

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .notFound: "That tunnel no longer exists."
        case .failed(let message): "\(message)"
        }
    }
}

@MainActor
private func runTunnelAction(_ entity: TunnelEntity, changesConnection: Bool = true,
                             _ action: (TunnelStore, UUID) async -> Void) async throws -> Tunnel {
    let store = AppModel.shared.store
    await store.refreshPolicy()
    await store.ensureLoaded()
    // Shortcuts must not get around what the administrator locked.
    if changesConnection, !store.canToggle {
        throw TunnelIntentError.failed(BackendError.managed.errorDescription ?? "")
    }
    guard store.tunnel(entity.id) != nil else { throw TunnelIntentError.notFound }
    await action(store, entity.id)
    guard let tunnel = store.tunnel(entity.id) else { throw TunnelIntentError.notFound }
    // Status includes the error; only an action fails on one.
    if changesConnection, let error = tunnel.lastError { throw TunnelIntentError.failed(error) }
    return tunnel
}

struct ConnectTunnelIntent: AppIntent {
    static let title: LocalizedStringResource = "Connect Tunnel"
    static let description = IntentDescription("Connects a WireGuard tunnel.")

    @Parameter(title: "Tunnel") var tunnel: TunnelEntity

    static var parameterSummary: some ParameterSummary { Summary("Connect \(\.$tunnel)") }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let result = try await runTunnelAction(tunnel) { await $0.connect($1, interactive: false) }
        return .result(dialog: "Connecting \(result.name).")
    }
}

struct DisconnectTunnelIntent: AppIntent {
    static let title: LocalizedStringResource = "Disconnect Tunnel"
    static let description = IntentDescription("Disconnects a WireGuard tunnel.")

    @Parameter(title: "Tunnel") var tunnel: TunnelEntity

    static var parameterSummary: some ParameterSummary { Summary("Disconnect \(\.$tunnel)") }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let result = try await runTunnelAction(tunnel) { await $0.disconnect($1) }
        return .result(dialog: "Disconnecting \(result.name).")
    }
}

struct ToggleTunnelIntent: AppIntent {
    static let title: LocalizedStringResource = "Toggle Tunnel"
    static let description = IntentDescription("Connects a WireGuard tunnel if it is off, and disconnects it if it is on.")

    @Parameter(title: "Tunnel") var tunnel: TunnelEntity

    static var parameterSummary: some ParameterSummary { Summary("Toggle \(\.$tunnel)") }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        // Read once the tunnels are loaded, which on a cold launch they are not yet.
        var wasOn = false
        let result = try await runTunnelAction(tunnel) { store, id in
            wasOn = await store.tunnel(id)?.isOnOrStarting ?? false
            await store.toggle(id, interactive: false)
        }
        return .result(dialog: wasOn ? "Disconnecting \(result.name)." : "Connecting \(result.name).")
    }
}

struct GetTunnelStatusIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Tunnel Status"
    static let description = IntentDescription("Returns whether a WireGuard tunnel is connected.")

    @Parameter(title: "Tunnel") var tunnel: TunnelEntity

    static var parameterSummary: some ParameterSummary { Summary("Get status of \(\.$tunnel)") }

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        // A running tunnel's health is read now; on a cold launch it is not known yet.
        let result = try await runTunnelAction(tunnel, changesConnection: false) { await $0.refresh($1) }
        return .result(value: result.statusText, dialog: "\(result.name): \(result.statusText)")
    }
}

enum TunnelConnectionChange: String, AppEnum {
    case connect, disconnect

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Action")
    static let caseDisplayRepresentations: [TunnelConnectionChange: DisplayRepresentation] = [
        .connect: "Connect", .disconnect: "Disconnect",
    ]
}

/// System Settings › Focus › Focus Filters.
struct TunnelFocusFilter: SetFocusFilterIntent {
    static let title: LocalizedStringResource = "Connect or Disconnect Tunnel"
    static let description = IntentDescription("Connects or disconnects a WireGuard tunnel when this Focus turns on.")

    // Optional: when the Focus turns off, macOS performs the filter again with every parameter at its default.
    @Parameter(title: "Tunnel") var tunnel: TunnelEntity?
    @Parameter(title: "Action", default: .connect) var change: TunnelConnectionChange

    var displayRepresentation: DisplayRepresentation {
        guard let tunnel else { return DisplayRepresentation(title: "Connect or Disconnect Tunnel") }
        return change == .connect ? DisplayRepresentation(title: "Connect \(tunnel.name)") : DisplayRepresentation(title: "Disconnect \(tunnel.name)")
    }

    func perform() async throws -> some IntentResult {
        // No tunnel: the Focus has ended. The tunnel stays as it is, since the user may have changed it meanwhile.
        guard let tunnel else { return .result() }
        try await setTunnel(tunnel, connected: change == .connect)
        return .result()
    }
}

/// Leaves a running tunnel alone. One that is off is still disconnected, which keeps On Demand from starting it.
@MainActor
private func setTunnel(_ entity: TunnelEntity, connected: Bool) async throws {
    _ = try await runTunnelAction(entity) { store, id in
        if !connected {
            await store.disconnect(id)
        } else if store.tunnel(id)?.isOnOrStarting == false {
            await store.connect(id, interactive: false)
        }
    }
}

struct OxtunShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: ConnectTunnelIntent(),
                    phrases: ["Connect \(\.$tunnel) with \(.applicationName)", "Connect a tunnel with \(.applicationName)"],
                    shortTitle: "Connect Tunnel", systemImageName: "checkmark.circle")
        AppShortcut(intent: DisconnectTunnelIntent(),
                    phrases: ["Disconnect \(\.$tunnel) with \(.applicationName)", "Disconnect a tunnel with \(.applicationName)"],
                    shortTitle: "Disconnect Tunnel", systemImageName: "circle")
        AppShortcut(intent: ToggleTunnelIntent(),
                    phrases: ["Toggle \(\.$tunnel) with \(.applicationName)"],
                    shortTitle: "Toggle Tunnel", systemImageName: "circle.lefthalf.filled")
        AppShortcut(intent: GetTunnelStatusIntent(),
                    phrases: ["Get status of \(\.$tunnel) with \(.applicationName)"],
                    shortTitle: "Tunnel Status", systemImageName: "info.circle")
    }
}
