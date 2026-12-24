import SwiftUI
import OxtunKit

/// One tunnel: its state, the figures that matter while it runs, and the
/// traffic graph. Configuration lives in the editor, detail in Diagnostics.
struct TunnelDetailView: View {
    @Environment(AppModel.self) private var model
    var tunnel: Tunnel
    var requestDelete: () -> Void
    #if DEBUG
    // Opens the sheet at launch so it can be looked at without a click.
    @State private var showingDiagnostics = CommandLine.arguments.contains("--diagnostics")
    #else
    @State private var showingDiagnostics = false
    #endif
    @State private var exporting = false
    @Binding var actionError: String?
    @State private var issue: ConfigIssue?

    private var store: TunnelStore { model.store }
    private var canModify: Bool { store.canModify(tunnel) }

    var body: some View {
        GeometryReader { geometry in
            form(plotHeight: min(max(geometry.size.height - Self.fixedHeight - PeerList.height(peers: tunnel.config?.peers.count ?? 0), 160), 420))
        }
    }

    /// Everything in the detail view except the plot itself and the peers, measured at default text size.
    private static let fixedHeight: CGFloat = 270

    private func form(plotHeight: CGFloat) -> some View {
        Form {
            Section {
                header
                ExtensionNotice()
                if let issue, canModify { issueNotice(issue) }
                // An administrator's tunnel shows its state only, without traffic figures.
                if tunnel.isUp, canModify { LiveStats(live: store.live(tunnel.id)) }
            }
            if tunnel.isUp, canModify {
                Section {
                    ThroughputGraph(live: store.live(tunnel.id), plotHeight: plotHeight)
                        .id(tunnel.id)
                        .padding(.vertical, 6)
                }
                Section {
                    PeerList(live: store.live(tunnel.id), peers: tunnel.config?.peers ?? [])
                }
            }
        }
        .formStyle(.grouped)
        .background(HostLabel(label: tunnel.name))
        .navigationTitle(tunnel.name)
        .toolbar(removing: .title)
        .toolbar { toolbar }
        .task(id: tunnel.wgQuick) {
            // Errors first: the notice has room for one.
            let issues = tunnel.config?.validate(localNetworks: LocalNetworks.current()) ?? []
            issue = issues.first { $0.severity == .error } ?? issues.first { !$0.isInformational }
        }
        .sheet(isPresented: $showingDiagnostics) {
            DiagnosticsView(tunnelID: tunnel.id)
        }
        .fileExporter(isPresented: $exporting, document: ConfDocument(text: canModify ? tunnel.wgQuick : ""),
                      contentType: ConfDocument.confType, defaultFilename: tunnel.name) { result in
            if case .failure = result { actionError = String(localized: "Couldn\u{2019}t export the tunnel. Choose a different location and try again.") }
        }
    }

    private func run(_ work: @escaping () async throws -> Void) {
        Task {
            do { try await work() } catch { actionError = error.localizedDescription }
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 14) {
            StatusDot(health: tunnel.health, size: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(tunnel.name).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                    .fixedSize(horizontal: false, vertical: true)
                StatusLine(tunnel: tunnel, live: store.live(tunnel.id))
            }
            Spacer()
            if store.canToggle {
                ConnectionSwitch(tunnel: tunnel) { Task { await store.toggle(tunnel.id) } }
                    .disabled(tunnel.state == .disconnecting || tunnel.config == nil)
            }
        }
        .padding(.vertical, 4)
    }

    private func issueNotice(_ issue: ConfigIssue) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: issue.severity == .error ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(issue.severity == .error ? Ink.error : .warning)
                .accessibilityLabel(issue.severity == .error ? "Error" : "Warning")
            Text(issue.localizedText).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button("Edit\u{2026}") { model.edit(tunnel) }
        }
        .font(.callout)
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Text(tunnel.name).font(.title3.bold()).foregroundStyle(Color(nsColor: .labelColor))
                .accessibilityAddTraits(.isHeader)
        }
        .sharedBackgroundVisibility(.hidden)
        ToolbarSpacer(.flexible)
        ToolbarItemGroup {
            if store.canToggle {
                Button("Reconnect", systemImage: "arrow.clockwise") {
                    Task { await store.reconnect(tunnel.id) }
                }
                .disabled(!tunnel.isUp)
                .help("Re-resolve endpoints and handshake again")
            }
            if canModify {
                Button("Edit", systemImage: "pencil") { model.edit(tunnel) }
                    .help("Edit this tunnel")
            }
            if canModify {
                ActionMenu(title: "More", systemImage: "ellipsis.circle") {
                    Button("Duplicate", systemImage: "plus.square.on.square") {
                        run { model.selection = try await store.duplicate(tunnel.id) }
                    }
                    Button("Export\u{2026}", systemImage: "square.and.arrow.up") { exporting = true }
                    Button("Diagnostics\u{2026}", systemImage: "stethoscope") { showingDiagnostics = true }
                    Divider()
                    Button("Delete\u{2026}", systemImage: "trash", role: .destructive) { requestDelete() }
                }
                .labelStyle(.iconOnly)
            } else {
                Button("Diagnostics", systemImage: "stethoscope") { showingDiagnostics = true }
                    .help("Show diagnostics for this tunnel")
            }
        }
    }
}

// The views below read `TunnelLive`, so they alone are redrawn each second.

/// Session totals. Current rates are the graph's own readouts, so they are not repeated here.
private struct LiveStats: View {
    var live: TunnelLive

    var body: some View {
        if let runtime = live.runtime {
            let elapsed = Int(Date().timeIntervalSince(runtime.startedAt))
            // Columns share the width; a long label wraps instead of being cut off.
            HStack(alignment: .top, spacing: 12) {
                stat("Received", DisplayFormat.bytes(live.totalRx), spoken: DisplayFormat.spokenBytes(live.totalRx))
                stat("Sent", DisplayFormat.bytes(live.totalTx), spoken: DisplayFormat.spokenBytes(live.totalTx))
                stat("Last Handshake", live.handshakeAge.map { DisplayFormat.age(seconds: $0) } ?? String(localized: "None yet", comment: "Tunnel detail in the main window. Shown under Last Handshake when there has not been one."))
                stat("Connected For", DisplayFormat.duration(seconds: elapsed), spoken: DisplayFormat.duration(seconds: elapsed, spoken: true))
            }
        }
    }

    private func stat(_ title: LocalizedStringKey, _ value: String, spoken: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption.weight(.medium)).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
            Text(value).font(.callout.weight(.semibold)).monospacedDigit().fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityAddTraits([.isStaticText, .updatesFrequently])
        .accessibilityValue(spoken ?? value)
    }
}

/// The status in words. Its own view, so the per-second handshake age redraws nothing else.
private struct StatusLine: View {
    let tunnel: Tunnel
    let live: TunnelLive

    var body: some View {
        Text(tunnel.statusText(live: live))
            .fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(tunnel.health == .error ? Ink.error : .secondary)
            .textSelection(.enabled)
    }
}

/// Keep the switch and its press action on the same AppKit element.
private struct ConnectionSwitch: NSViewRepresentable {
    let tunnel: Tunnel
    let toggle: () -> Void

    func makeNSView(context: Context) -> Control {
        let view = Control()
        view.controlSize = .large
        view.target = view
        view.action = #selector(Control.press)
        return view
    }

    func updateNSView(_ view: Control, context: Context) {
        view.toggle = toggle
        view.setAccessibilityLabel(String(localized: "Connect \(tunnel.name)"))
        view.isEnabled = context.environment.isEnabled
        view.state = tunnel.isOnOrStarting ? .on : .off
    }

    final class Control: NSSwitch {
        var toggle: (() -> Void)?
        @objc func press() { toggle?() }
    }
}
