import SwiftUI
import UniformTypeIdentifiers
import OxtunKit

/// The menu bar icon. It stays alive for the whole run, so it also hands the
/// window-opening actions to non-view code.
struct MenuBarLabel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        let state = model.store.aggregate
        Image(systemName: state.symbol)
            .accessibilityLabel(state.label)
            .task {
                model.registerWindowActions(openDashboard: { openWindow(id: WindowID.dashboard) },
                                            openSettings: { openSettings() })
            }
    }
}

struct MenuBarView: View {
    @Environment(AppModel.self) private var model
    @State private var importing = false
    @State private var dropTargeted = false
    @FocusState private var focusedRow: UUID?

    var body: some View {
        let store = model.store
        VStack(spacing: 0) {
            header
            Divider()
            if !store.tunnels.isEmpty, model.activator?.attentionMessage != nil {
                ExtensionNotice().padding(.horizontal, 14).padding(.vertical, 8)
                Divider()
            }
            if store.tunnels.isEmpty {
                EmptyTunnelsView { importing = true }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(store.grouped, id: \.group) { section in
                            if let group = section.group {
                                Text(group)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(Ink.secondary)
                                    .padding(.horizontal, 10)
                                    .padding(.top, 8)
                                    .accessibilityAddTraits(.isHeader)
                            }
                            ForEach(section.tunnels) { tunnel in
                                MenuBarTunnelRow(tunnel: tunnel, focused: $focusedRow)
                            }
                        }
                    }
                    .padding(6)
                }
                .frame(maxHeight: 420)
                .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            footer
        }
        .frame(width: 340)
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 10).strokeBorder(Color.accentColor, lineWidth: 2).padding(3).accessibilityHidden(true)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard model.store.canEditTunnels else { return false }
            model.importer.open(urls)
            return true
        } isTargeted: { dropTargeted = $0 && model.store.canEditTunnels }
        .fileImporter(isPresented: $importing, allowedContentTypes: ImportCoordinator.contentTypes, allowsMultipleSelection: true) { result in
            model.importer.picked(result)
        }
        .importNotices(model.importer, inline: model.store.tunnels.isEmpty)
        .tracksVisibleSurface()
        .onExitCommand(perform: closePopover)
        .onMoveCommand(perform: moveFocus)
        .onAppear { if store.canToggle { focusedRow = store.grouped.first?.tunnels.first?.id } }
    }

    private var header: some View {
        HStack {
            Text(verbatim: OxtunProduct.name).font(.headline).accessibilityAddTraits(.isHeader)
            Spacer()
            Text(headerStatus).font(.subheadline).foregroundStyle(Ink.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var headerStatus: String {
        let up = model.store.tunnels.filter(\.isUp).count
        return up == 0 ? String(localized: "Not connected") : String(localized: "\(up) tunnels connected")
    }

    private var footer: some View {
        VStack(spacing: 0) {
            if model.store.canEditTunnels {
                if !model.store.tunnels.isEmpty {
                    FooterButton("Import Tunnel\u{2026}", symbol: "square.and.arrow.down") { importing = true }
                }
                FooterButton("Paste Tunnel from Clipboard", symbol: "doc.on.clipboard") { model.importer.pasteFromClipboard() }
                    .fieldError(model.importer.inlineError(fromClipboard: true))
            }
            FooterButton("Open Dashboard", symbol: "macwindow", shortcut: "d") {
                closePopover()
                model.openDashboard()
            }
            FooterButton("Settings\u{2026}", symbol: "gearshape", shortcut: ",") {
                closePopover()
                model.openSettings()
            }
            if model.updates.isAvailable, model.updates.installPending {
                // Downloaded, and waiting for no tunnel to be up. Asked for here, it is installed at once.
                FooterButton("Install Update and Relaunch", symbol: "arrow.down.circle.fill") {
                    closePopover()
                    model.updates.installNow()
                }
            } else if model.updates.isAvailable {
                // An update found in the background waits here; it never opens a window by itself.
                FooterButton(model.updates.reminding ? "Update Available\u{2026}" : "Check for Updates\u{2026}",
                             symbol: model.updates.reminding ? "arrow.down.circle.fill" : "arrow.down.circle") {
                    closePopover()
                    model.updates.check()
                }
                .disabled(!model.updates.canCheck && !model.updates.reminding)
            }
            if model.updates.awaitsAdministrator {
                Text("An update is available. Your administrator installs it.")
                    .font(.caption).foregroundStyle(Ink.secondary)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider().padding(.vertical, 4)
            FooterButton("Quit \(OxtunProduct.name)", symbol: "power", shortcut: "q") { NSApp.terminate(nil) }
        }
        .padding(6)
    }

    /// The popover does not close itself when another window takes over.
    private func closePopover() {
        NSApp.keyWindow?.close()
    }

    private func moveFocus(_ direction: MoveCommandDirection) {
        guard model.store.canToggle, focusedRow != nil else { return }
        let ids = model.store.grouped.flatMap(\.tunnels).filter { $0.config != nil && $0.state != .disconnecting }.map(\.id)
        guard !ids.isEmpty else { return }
        let current = focusedRow.flatMap { ids.firstIndex(of: $0) }
        switch direction {
        case .down: focusedRow = ids[min((current ?? -1) + 1, ids.count - 1)]
        case .up: focusedRow = ids[max((current ?? 1) - 1, 0)]
        default: break
        }
    }
}

private struct FooterButton: View {
    var title: LocalizedStringKey
    var symbol: String
    var shortcut: KeyEquivalent?
    var action: () -> Void
    @State private var hovering = false

    init(_ title: LocalizedStringKey, symbol: String, shortcut: KeyEquivalent? = nil, action: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.shortcut = shortcut
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol).frame(width: 18).foregroundStyle(Ink.secondary).accessibilityHidden(true)
                Text(title).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                Spacer()
                if let shortcut {
                    Text(verbatim: "\u{2318}\(String(shortcut.character).uppercased())").foregroundStyle(Ink.secondary)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
            .background(hovering ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .keyboardOutline()
        .onHover { hovering = $0 }
        .modifier(OptionalShortcut(key: shortcut))
    }
}

private struct OptionalShortcut: ViewModifier {
    var key: KeyEquivalent?
    func body(content: Content) -> some View {
        if let key { content.keyboardShortcut(key, modifiers: .command) } else { content }
    }
}

private struct MenuBarTunnelRow: View {
    @Environment(AppModel.self) private var model
    var tunnel: Tunnel
    var focused: FocusState<UUID?>.Binding
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 10) {
            StatusDot(health: tunnel.health)
            VStack(alignment: .leading, spacing: 2) {
                Button(action: showInDashboard) {
                    Text(tunnel.name).font(.body.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                }
                .buttonStyle(.plain)
                .keyboardOutline()
                .accessibilityLabel("\(tunnel.name), \(tunnel.statusText)")
                .help("Show in Dashboard")
                if let attention {
                    Text(attention).font(.caption).foregroundStyle(tunnel.health == .error ? Ink.error : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityHidden(true)
                } else if showsTraffic {
                    LiveRates(live: model.store.live(tunnel.id))
                }
            }
            Spacer(minLength: 4)
            if showsTraffic {
                LiveSparkline(live: model.store.live(tunnel.id)).frame(width: 52, height: 20)
            }
            if model.store.canToggle {
                Toggle(tunnel.name, isOn: Binding(
                    get: { tunnel.isOnOrStarting },
                    set: { _ in Task { await model.store.toggle(tunnel.id) } }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .focused(focused, equals: tunnel.id)
                .controlSize(.small)
                .disabled(tunnel.state == .disconnecting || tunnel.config == nil)
                .accessibilityLabel("Connect \(tunnel.name)")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(hovering ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
        .overlay {
            if focused.wrappedValue == tunnel.id {
                RoundedRectangle(cornerRadius: 8).strokeBorder(Color.accentColor, lineWidth: 2)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .onHover { hovering = $0 }
        .contextMenu {
            if model.store.canToggle {
                Button(tunnel.isOnOrStarting ? "Disconnect" : "Connect") { Task { await model.store.toggle(tunnel.id) } }
                if tunnel.isUp { Button("Reconnect") { Task { await model.store.reconnect(tunnel.id) } } }
                Divider()
            }
            Button("Show in Dashboard", action: showInDashboard)
            if model.store.canModify(tunnel) {
                Button("Edit\u{2026}") {
                    NSApp.keyWindow?.close()
                    model.edit(tunnel)
                }
            }
        }
    }

    private func showInDashboard() {
        model.selection = tunnel.id
        NSApp.keyWindow?.close()
        model.openDashboard()
    }

    /// An administrator's tunnel shows its state only, without traffic figures.
    private var showsTraffic: Bool { tunnel.isUp && model.store.canModify(tunnel) }

    /// Shown in place of the rates only when the row needs the user's attention.
    private var attention: String? {
        switch tunnel.health {
        case .healthy: nil
        case .off: tunnel.lastError
        case .connecting, .degraded, .error: tunnel.statusText
        }
    }
}

/// Current rates; the only part of a row that changes every second.
private struct LiveRates: View {
    var live: TunnelLive

    var body: some View {
        RateLabel(sample: live.samples.last)
    }
}

#if DEBUG
#Preview("Popover") {
    MenuBarView().environment(AppModel.preview())
}
#endif
