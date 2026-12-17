import SwiftUI
import UniformTypeIdentifiers
import OxtunKit

enum WindowID {
    static let dashboard = "dashboard"
}

struct DashboardView: View {
    @Environment(AppModel.self) private var model
    @State private var deletion: Tunnel?
    @State private var actionError: String?
    @State private var importing = false
    @State private var dropTargeted = false

    var body: some View {
        @Bindable var model = model
        split
        .frame(minWidth: 760, minHeight: 480)
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor, lineWidth: 3).padding(6)
                    .allowsHitTesting(false).accessibilityHidden(true)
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
        .confirmationDialog("Delete \u{201C}\(deletion?.name ?? "")\u{201D}?", isPresented: Binding(
            get: { deletion != nil }, set: { if !$0 { deletion = nil } }
        ), presenting: deletion) { tunnel in
            Button("Delete Tunnel", role: .destructive) {
                Task {
                    do { try await model.store.delete(tunnel.id) }
                    catch { actionError = error.localizedDescription }
                }
            }
        } message: { _ in
            Text("The configuration and its private key are removed from this Mac. This cannot be undone.")
        }
        .alert(actionError ?? "", isPresented: Binding(get: { actionError != nil }, set: { if !$0 { actionError = nil } })) {
            Button("OK", role: .cancel) {}
        }
        .accessibilityHidden(model.editorRequest != nil)
        .sheet(item: $model.editorRequest) { request in
            TunnelEditorView(request: request)
        }
        .importNotices(model.importer, inline: model.store.tunnels.isEmpty && model.store.loadError == nil)
        .background(HostLabel(label: OxtunProduct.name))
        .tracksVisibleSurface()
        .onChange(of: model.importer.lastImported) { _, id in
            if let id { model.selection = id }
        }
        .onChange(of: model.store.tunnels.map(\.id), initial: true) { _, ids in
            // Keep something selected so the detail pane is never blank without reason.
            if model.selection.map(ids.contains) != true { model.selection = ids.first }
        }
    }

    private var split: some View {
        @Bindable var model = model
        return NavigationSplitView {
            List(selection: $model.selection) {
                ForEach(model.store.grouped, id: \.group) { section in
                    let title = section.group ?? String(localized: "Tunnels")
                    Section {
                        ForEach(section.tunnels) { tunnel in
                            SidebarRow(tunnel: tunnel).tag(tunnel.id)
                        }
                    } header: {
                        Text(title).foregroundStyle(Ink.secondary).background(HostLabel(label: title))
                    }
                }
            }
            .background(HostLabel(label: String(localized: "Tunnels")))
            .onDeleteCommand {
                if let tunnel = model.store.tunnel(model.selection), model.store.canModify(tunnel) {
                    deletion = tunnel
                }
            }
            .navigationSplitViewColumnWidth(min: 210, ideal: 240, max: 320)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                // The empty state already carries the one call to action.
                if !model.store.tunnels.isEmpty, model.store.canEditTunnels {
                    HStack {
                        ActionMenu(title: "Add Tunnel", systemImage: "plus") {
                            AddTunnelMenuItems { importing = true }
                        }
                        .buttonStyle(.plain)
                        .keyboardOutline()
                        .fixedSize()
                        Spacer()
                    }
                    .padding(10)
                }
            }
        } detail: {
            if let tunnel = model.store.tunnel(model.selection) {
                TunnelDetailView(tunnel: tunnel, requestDelete: { deletion = tunnel }, actionError: $actionError)
            } else if let error = model.store.loadError {
                ContentUnavailableView {
                    Label("Couldn\u{2019}t Load Tunnels", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("Try Again") { Task { await model.store.reload() } }
                }
            } else {
                EmptyTunnelsView { importing = true }
            }
        }
        .navigationTitle(OxtunProduct.name)
    }
}

private struct SidebarRow: View {
    @Environment(AppModel.self) private var model
    var tunnel: Tunnel

    var body: some View {
        HStack(spacing: 8) {
            StatusDot(health: tunnel.health)
            VStack(alignment: .leading, spacing: 1) {
                Text(tunnel.name).fixedSize(horizontal: false, vertical: true)
                Text(tunnel.statusText).font(.caption).foregroundStyle(Ink.secondary).fixedSize(horizontal: false, vertical: true)
            }
            // An administrator's tunnel shows its state only, without traffic figures.
            if tunnel.isUp, model.store.canModify(tunnel) {
                Spacer(minLength: 4)
                LiveSparkline(live: model.store.live(tunnel.id)).frame(width: 44, height: 18)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(tunnel.name), \(tunnel.statusText)")
        .contextMenu {
            if model.store.canToggle {
                Button(tunnel.isOnOrStarting ? "Disconnect" : "Connect") { Task { await model.store.toggle(tunnel.id) } }
            }
            if model.store.canModify(tunnel) {
                Button("Edit\u{2026}") { model.edit(tunnel) }
            }
        }
    }
}

#if DEBUG
#Preview("Dashboard") {
    DashboardView().environment(AppModel.preview()).frame(width: 980, height: 700)
}
#endif
