import SwiftUI
import OxtunKit

/// Opaque text and state colors on window, grouped and selected backgrounds.
enum Ink: ShapeStyle {
    case secondary, healthy, warning, error

    func resolve(in environment: EnvironmentValues) -> Color {
        if environment.backgroundProminence == .increased { return .white }
        let dark = environment.colorScheme == .dark
        if environment.colorSchemeContrast == .increased { return dark ? .white : .black }
        switch self {
        case .secondary: return Color(white: dark ? 0.78 : 0.34)
        case .healthy: return dark ? Color(red: 0.25, green: 0.85, blue: 0.45) : Color(red: 0.02, green: 0.45, blue: 0.21)
        case .warning: return dark ? Color(red: 1, green: 0.65, blue: 0.28) : Color(red: 0.68, green: 0.31, blue: 0.02)
        case .error: return dark ? Color(red: 1, green: 0.56, blue: 0.55) : Color(red: 0.73, green: 0.10, blue: 0.16)
        }
    }
}

/// Only expose severity when it adds information to the adjacent status.
struct StatusDot: View {
    var health: DisplayHealth
    var size: CGFloat = 11
    private var ink: Ink {
        switch health {
        case .off: .secondary
        case .connecting, .degraded: .warning
        case .healthy: .healthy
        case .error: .error
        }
    }

    var body: some View {
        Image(systemName: health.symbol)
            .font(.system(size: size, weight: .semibold))
            .foregroundStyle(ink)
            .frame(width: size + 5)
            .accessibilityLabel(health.label)
            .accessibilityHidden(health != .degraded && health != .error)
    }
}

/// "↓ 1.2 MB/s  ↑ 80 kB/s" with stable digit widths so rows do not jitter.
struct RateLabel: View {
    var sample: RateSample?

    var body: some View {
        FlowLayout(spacing: 8) {
            part("arrow.down", sample?.rx) { String(localized: "Download \($0)", comment: "Menu bar menu. Accessibility label of a connected tunnel\u{2019}s download rate. The placeholder is a rate such as \u{201C}1.2 MB/s\u{201D}.") }
            part("arrow.up", sample?.tx) { String(localized: "Upload \($0)", comment: "Menu bar menu. Accessibility label of a connected tunnel\u{2019}s upload rate. The placeholder is a rate such as \u{201C}1.2 MB/s\u{201D}.") }
        }
        .font(.caption)
        .monospacedDigit()
        .foregroundStyle(Ink.secondary)
    }

    private func part(_ symbol: String, _ value: Double?, spoken: (String) -> String) -> some View {
        let text = value.map { DisplayFormat.rate($0) } ?? "\u{2013}"
        return HStack(spacing: 2) {
            Image(systemName: symbol).imageScale(.small).accessibilityHidden(true)
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits([.isStaticText, .updatesFrequently])
        .accessibilityLabel(spoken(value.map(DisplayFormat.spokenRate) ?? String(localized: "No data yet")))
    }
}

/// A row's sparkline, observing only that tunnel's history.
struct LiveSparkline: View {
    var live: TunnelLive

    var body: some View {
        ThroughputSparkline(samples: live.samples)
    }
}

/// Counts a view as an on-screen surface while its window is really visible
/// (not closed, minimised, covered or on another Space), so the store only polls fast for something that can be seen.
private struct SurfaceTracking: ViewModifier {
    @Environment(AppModel.self) private var model
    @State private var visible = false

    func body(content: Content) -> some View {
        content
            .background(WindowVisibilityReader(isVisible: $visible))
            .onChange(of: visible) { _, isVisible in
                if isVisible { model.store.surfaceAppeared() } else { model.store.surfaceDisappeared() }
            }
            .onDisappear {
                // onChange does not run for a view that is going away.
                if visible {
                    visible = false
                    model.store.surfaceDisappeared()
                }
            }
    }
}

/// Reports whether the hosting window is actually on screen, so the graph can
/// stop animating when it is covered, minimised or on another Space.
struct WindowVisibilityReader: NSViewRepresentable {
    @Binding var isVisible: Bool

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.onChange = { isVisible = $0 }
        return view
    }

    func updateNSView(_ view: ProbeView, context: Context) {
        view.onChange = { isVisible = $0 }
    }

    final class ProbeView: NSView {
        var onChange: ((Bool) -> Void)?
        private var observer: NSObjectProtocol?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            if let window {
                observer = NotificationCenter.default.addObserver(
                    forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.report() }
                }
            }
            report()
        }

        private func report() {
            // A view taken out of its window is no longer visible.
            let visible = window?.occlusionState.contains(.visible) ?? false
            // Deferred: this can fire during a SwiftUI update.
            DispatchQueue.main.async { [onChange] in onChange?(visible) }
        }
    }
}

// SwiftUI labels the content inside a window, split pane or section header.
// Label the AppKit group that hosts it as well.
private protocol SwiftUIHost {}
extension NSHostingView: SwiftUIHost {}

struct HostLabel: NSViewRepresentable {
    let label: String

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        DispatchQueue.main.async {
            sequence(first: view, next: \.superview)
                .first { $0 is SwiftUIHost }?.setAccessibilityLabel(label)
        }
    }
}

/// Click, Space and AXPress all open the same native menu at the button.
struct ActionMenu<Items: View>: View {
    @Environment(AppModel.self) private var model
    @State private var anchor = NSView()
    let title: LocalizedStringKey
    let systemImage: String
    @ViewBuilder var items: Items

    var body: some View {
        Button {
            NSHostingMenu(rootView: items.environment(model)).popUp(positioning: nil, at: .zero, in: anchor)
        } label: {
            HStack(spacing: 4) {
                Label(title, systemImage: systemImage)
                Image(systemName: "chevron.down").font(.caption2.bold()).accessibilityHidden(true)
            }
        }
        .background(Anchor(view: anchor))
    }

    private struct Anchor: NSViewRepresentable {
        let view: NSView
        func makeNSView(context: Context) -> NSView { view }
        func updateNSView(_ view: NSView, context: Context) {}
    }
}

/// Supplement the translucent system ring on plain controls and custom content.
private struct KeyboardOutline: ViewModifier {
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        content.focused($focused).overlay {
            if focused {
                RoundedRectangle(cornerRadius: 5).inset(by: -2)
                    .stroke(Color.accentColor, lineWidth: 2)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
    }
}

extension View {
    func keyboardOutline() -> some View { modifier(KeyboardOutline()) }

    func fieldError(_ message: String?) -> some View {
        accessibilityCustomContent(AccessibilityCustomContentKey("Error"), message.map { Text(verbatim: $0) }, importance: .high)
    }

    func tracksVisibleSurface() -> some View { modifier(SurfaceTracking()) }

    /// Shows import results and errors on whichever surface is frontmost.
    /// With `inline` the surface shows the notice itself (the empty state does), so no alert is raised.
    func importNotices(_ importer: ImportCoordinator, inline: Bool) -> some View {
        alert(importer.notice?.title ?? "", isPresented: Binding(
            get: { importer.notice != nil && !inline }, set: { if !$0 { importer.notice = nil } }
        ), presenting: importer.notice) { _ in
            Button("OK", role: .cancel) {}
        } message: { notice in
            Text(notice.message)
        }
    }
}

/// Wraps children onto as many lines as needed.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(width: proposal.width ?? .infinity, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = arrange(width: bounds.width, subviews: subviews)
        for (index, origin) in result.origins.enumerated() {
            subviews[index].place(at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y),
                                  proposal: ProposedViewSize(width: min(result.sizes[index].width, bounds.width), height: nil))
        }
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> (size: CGSize, origins: [CGPoint], sizes: [CGSize]) {
        var origins: [CGPoint] = []
        var sizes: [CGSize] = []
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, maxWidth: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(ProposedViewSize(width: width.isFinite ? width : nil, height: nil))
            if x > 0, x + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            origins.append(CGPoint(x: x, y: y))
            sizes.append(size)
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            maxWidth = max(maxWidth, x - spacing)
        }
        return (CGSize(width: width.isFinite ? width : maxWidth, height: y + rowHeight), origins, sizes)
    }
}

/// Editable list of short values (CIDRs, DNS servers, SSIDs) shown as removable tokens.
struct TokenField: View {
    var title: LocalizedStringKey
    @Binding var tokens: [String]
    var error: String?
    var prompt: Text
    /// Returns false for tokens that should be drawn as invalid.
    var isValid: (String) -> Bool = { _ in true }
    /// Ends a token: what wg-quick separates list entries with, and line breaks from a paste.
    var isSeparator: (Character) -> Bool = { $0 == "," || $0 == " " || $0 == "\t" || $0.isNewline }
    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !tokens.isEmpty {
                FlowLayout {
                    ForEach(Array(tokens.enumerated()), id: \.offset) { index, token in
                        tokenView(token, index: index)
                    }
                }
            }
            TextField(title, text: $draft, prompt: prompt)
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.leading)
                .focused($focused)
                .onChange(of: focused) { if !focused { commit() } }
                .onSubmit(commit)
                .onChange(of: draft) { _, value in
                    // Typing or pasting a separator finishes the token.
                    if value.contains(where: isSeparator) { commit() }
                }
                .accessibilityLabel(title)
                .fieldError(error)
        }
        // Without this an unfinished token would be lost when the field loses focus by saving.
        .onDisappear(perform: commit)
    }

    private func tokenView(_ token: String, index: Int) -> some View {
        let valid = isValid(token)
        return HStack(spacing: 4) {
            if !valid {
                Image(systemName: "exclamationmark.triangle.fill").imageScale(.small).foregroundStyle(Ink.error)
                    .accessibilityLabel("Invalid")
            }
            Text(token).font(.callout.monospaced()).fixedSize(horizontal: false, vertical: true)
            Button {
                tokens.remove(at: index)
            } label: {
                Image(systemName: "xmark").imageScale(.small).fontWeight(.semibold)
            }
            .buttonStyle(.plain)
            .keyboardOutline()
            .foregroundStyle(Ink.secondary)
            .accessibilityLabel("Remove \(token)")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(.quaternary, in: Capsule())
        .overlay { if !valid { Capsule().strokeBorder(Ink.error) } }
    }

    private func commit() {
        let parts = draft.split(whereSeparator: isSeparator).map(String.init)
        for part in parts where !tokens.contains(part) { tokens.append(part) }
        draft = ""
    }
}

/// The ways to add a tunnel, shared by the popover, sidebar and menus.
struct AddTunnelMenuItems: View {
    @Environment(AppModel.self) private var model
    var importFile: () -> Void

    var body: some View {
        Button("Import from File\u{2026}", systemImage: "square.and.arrow.down", action: importFile)
        Button("Paste from Clipboard", systemImage: "doc.on.clipboard") { model.importer.pasteFromClipboard() }
        Button("Scan QR Code on Screen\u{2026}", systemImage: "qrcode.viewfinder") { model.importer.scanScreen() }
        Divider()
        Button("New Empty Tunnel", systemImage: "plus") { model.newEmptyTunnel() }
    }
}

/// Shown wherever there are no tunnels yet: one action, and failures right under it.
/// On a managed Mac there is nothing for the user to do, so it is a single line.
struct EmptyTunnelsView: View {
    @Environment(AppModel.self) private var model
    var importFile: () -> Void

    var body: some View {
        if model.store.canEditTunnels {
            VStack(spacing: 12) {
                Image(systemName: "square.and.arrow.down")
                    .font(.system(size: 30, weight: .light))
                    .foregroundStyle(Ink.secondary)
                    .accessibilityHidden(true)
                Button("Import Tunnel\u{2026}", action: importFile)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                    .fieldError(model.importer.inlineError(fromClipboard: false))
                Text("or drop a .conf file or a picture of a QR code here").font(.callout).foregroundStyle(Ink.secondary)
                Button("Scan QR Code on Screen\u{2026}") { model.importer.scanScreen() }
                    .buttonStyle(.link)
                Button("New Empty Tunnel") { model.newEmptyTunnel() }
                    .buttonStyle(.link)
                ExtensionNotice().frame(maxWidth: 420)
                if let notice = model.importer.notice {
                    let error = Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(notice.title).fixedSize(horizontal: false, vertical: true)
                            if !notice.message.isEmpty {
                                Text(notice.message).foregroundStyle(Ink.secondary).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    } icon: {
                        Image(systemName: "xmark.octagon.fill").foregroundStyle(Ink.error).accessibilityLabel("Error")
                    }
                    .font(.callout)
                    .accessibilityElement(children: .combine)
                    ViewThatFits(in: .vertical) {
                        error
                        ScrollView { error }.frame(height: 120)
                    }
                    .frame(maxHeight: 140)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 4)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Text("No tunnels have been assigned to this Mac yet.")
                .foregroundStyle(Ink.secondary)
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// Inline state of the system extension, shown next to the action that needs it.
/// Renders nothing unless the user has to do something.
struct ExtensionNotice: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let activator = model.activator, let message = activator.attentionMessage {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Ink.warning).accessibilityLabel("Action needed")
                Text(message).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                switch activator.state {
                case .awaitingApproval:
                    Button("Open System Settings") { activator.openSystemSettings() }
                case .failed:
                    Button("Retry") { activator.activate() }
                default:
                    EmptyView()
                }
            }
            .font(.callout)
        }
    }
}

#if DEBUG
#Preview("No tunnels") {
    DashboardView().environment(AppModel(sampleBackend: DemoBackend(populated: false))).frame(width: 900, height: 560)
}
#endif
