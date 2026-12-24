import SwiftUI
import OxtunKit

/// A running tunnel's peers, one row each. Reads `TunnelLive`, so it alone is redrawn each second.
struct PeerList: View {
    var live: TunnelLive
    var peers: [PeerConfig]

    /// About how tall the section is, so the graph above it leaves room for the first few rows.
    static func height(peers count: Int) -> CGFloat { count == 0 ? 0 : 56 + 40 * CGFloat(min(count, 3)) }

    var body: some View {
        if let runtime = live.runtime, !runtime.stats.peers.isEmpty {
            Grid(alignment: .topLeading, horizontalSpacing: 12, verticalSpacing: 8) {
                GridRow {
                    heading("Peer")
                    // The one column whose text can be long takes the width the others leave.
                    heading("Endpoint").frame(maxWidth: .infinity, alignment: .leading)
                    heading("Last Handshake")
                    heading("Received")
                    heading("Sent")
                }
                .accessibilityHidden(true)
                ForEach(Array(runtime.stats.peers.enumerated()), id: \.offset) { index, sample in
                    let peer = peers.first { $0.publicKey == sample.publicKey }
                    row(sample, number: index + 1, endpoint: sample.endpoint ?? peer?.endpoint?.description,
                        status: PeerStatus(sample, peer: peer, tunnel: runtime.health))
                }
            }
            // Without this the form measures the grid before the columns are settled and cuts off the last row.
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func heading(_ title: LocalizedStringKey) -> some View {
        Text(title).font(.caption.weight(.medium)).fixedSize(horizontal: false, vertical: true)
    }

    /// One VoiceOver stop per peer, on its first cell: position and status, then the figures under the column titles.
    private func row(_ sample: EngineStats.Peer, number: Int, endpoint: String?, status: PeerStatus) -> some View {
        let key = DisplayFormat.shortKey(sample.publicKey)
        let handshake = sample.lastHandshakeAgeSecs.map { DisplayFormat.age(seconds: $0) }
            ?? String(localized: "None yet", comment: "Tunnel detail in the main window. Shown under Last Handshake when there has not been one.")
        return GridRow {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                StatusDot(health: status.health)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: key).font(.callout.monospaced()).fixedSize()
                    Text(status.label).font(.caption).foregroundStyle(Ink.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .help(sample.publicKey.base64)
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits([.isStaticText, .updatesFrequently])
            .accessibilityLabel("Peer \(number)")
            .accessibilityValue(status.label)
            .accessibilityCustomContent("Public Key", Text(verbatim: key).speechSpellsOutCharacters())
            .accessibilityCustomContent(AccessibilityCustomContentKey("Endpoint"), endpoint.map { Text(verbatim: $0) }, importance: .high)
            .accessibilityCustomContent("Last Handshake", handshake, importance: .high)
            .accessibilityCustomContent("Received", DisplayFormat.spokenBytes(sample.rxBytes), importance: .high)
            .accessibilityCustomContent("Sent", DisplayFormat.spokenBytes(sample.txBytes), importance: .high)
            Group {
                Text(verbatim: endpoint ?? "\u{2013}").textSelection(.enabled)
                Text(handshake)
                Text(DisplayFormat.bytes(sample.rxBytes))
                Text(DisplayFormat.bytes(sample.txBytes))
            }
            .font(.callout).monospacedDigit()
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityHidden(true)
        }
    }
}
