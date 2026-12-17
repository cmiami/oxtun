import Accessibility
import SwiftUI
import OxtunKit

/// The live traffic instrument: download and upload on one axis, scrolling
/// continuously, with large current-rate readouts.
struct ThroughputGraph: View {
    var live: TunnelLive
    @State private var snapshot: [RateSample]?
    @State private var cursor: RateSample?
    @FocusState private var focused: Bool

    private var samples: [RateSample] { snapshot ?? live.samples }

    enum Window: Int, CaseIterable, Identifiable {
        case oneMinute = 60, fiveMinutes = 300, fifteenMinutes = 900
        var id: Int { rawValue }
        /// "5 min", for the segmented control.
        var label: String {
            Duration.seconds(rawValue).formatted(.units(allowed: [.minutes], width: .abbreviated))
        }

        var accessibilityLabel: String {
            switch self {
            case .oneMinute: String(localized: "Throughput graph, last minute")
            case .fiveMinutes: String(localized: "Throughput graph, last 5 minutes")
            case .fifteenMinutes: String(localized: "Throughput graph, last 15 minutes")
            }
        }

        var idleCaption: String {
            switch self {
            case .oneMinute: String(localized: "No traffic in the last minute")
            case .fiveMinutes: String(localized: "No traffic in the last 5 minutes")
            case .fifteenMinutes: String(localized: "No traffic in the last 15 minutes")
            }
        }
    }

    @AppStorage("throughputWindow") private var window: Window = .oneMinute
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @ScaledMetric(relativeTo: .caption2) private var axisHeight = 16.0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var scale = GraphScale()
    @State private var hoverX: CGFloat?
    @State private var windowVisible = true
    @State private var curves = CurveCache()

    /// Height of the plot area; the detail view gives it the room the window has.
    var plotHeight: CGFloat = 180

    var body: some View {
        // Everything here runs once per new sample or hover move, never per frame; the curves only per sample.
        let (download, upload) = curves.curves(for: samples)
        let descriptor = GraphDescriptor(samples: samples, window: window, paused: snapshot != nil)
        let animated = snapshot == nil && !reduceMotion && windowVisible && hoverX == nil && samples.count > 1

        VStack(alignment: .leading, spacing: 12) {
            header(peak: descriptor.peak)
            GeometryReader { geometry in
                plot(download: download, upload: upload, size: geometry.size, animated: animated, descriptor: descriptor)
            }
            .frame(height: plotHeight)
            .onContinuousHover { phase in
                switch phase {
                case .active(let location):
                    hoverX = location.x
                    cursor = nil
                case .ended: hoverX = nil
                }
            }
            .background(WindowVisibilityReader(isVisible: $windowVisible))
            .focusable()
            .focused($focused)
            .overlay {
                if focused { RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor, lineWidth: 2).allowsHitTesting(false) }
            }
            .onChange(of: focused) { cursor = nil }
            .onChange(of: window) { cursor = nil }
            .onKeyPress(keys: [.leftArrow, .rightArrow]) { key in
                let points = descriptor.points
                guard !points.isEmpty else { return .ignored }
                if snapshot == nil { snapshot = samples }
                let index = cursor.flatMap { points.firstIndex(of: $0) } ?? points.count - 1
                cursor = points[min(points.count - 1, max(0, index + (key.key == .leftArrow ? -1 : 1)))]
                return .handled
            }
            .onKeyPress(.escape) {
                guard cursor != nil else { return .ignored }
                cursor = nil
                return .handled
            }
        }
    }

    // MARK: Header

    /// One row when it fits; otherwise the window controls move under the readouts, so no label is cut short.
    private func header(peak: Double) -> some View {
        let readouts = HStack(alignment: .lastTextBaseline, spacing: 28) {
            readout(.download, value: samples.last?.rx)
            readout(.upload, value: samples.last?.tx)
        }
        let controls = FlowLayout(spacing: 14) {
            if peak > 0 {
                HStack(spacing: 5) {
                    Circle().strokeBorder(TrafficSeries.download.color(colorScheme), lineWidth: 1.5).frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                    Text("Peak \(DisplayFormat.rate(peak))", comment: "Tunnel detail in the main window, above the graph. The highest rate in the graph, such as \u{201C}Peak 3.4 MB/s\u{201D}.").font(.caption.weight(.medium)).monospacedDigit().foregroundStyle(.primary)
                        .accessibilityLabel("Peak download \(DisplayFormat.spokenRate(peak))")
                }
            }
            Picker("Time window", selection: $window) {
                ForEach(Window.allCases) { span in
                    Text(verbatim: span.label)
                        .accessibilityLabel(Duration.seconds(span.rawValue).formatted(.units(allowed: [.minutes], width: .wide)))
                        .tag(span)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .fixedSize()
            Button(snapshot == nil ? "Pause graph" : "Resume graph", systemImage: snapshot == nil ? "pause" : "play") {
                snapshot = snapshot == nil ? samples : nil
                cursor = nil
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .disabled(samples.isEmpty && snapshot == nil)
            .keyboardOutline()
        }
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .lastTextBaseline, spacing: 28) {
                readouts
                Spacer(minLength: 0)
                controls
            }
            VStack(alignment: .leading, spacing: 10) {
                readouts
                controls
            }
        }
    }

    private func readout(_ series: TrafficSeries, value: Double?) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                Image(systemName: series.symbol).font(.caption.weight(.bold)).foregroundStyle(series.color(colorScheme))
                    .accessibilityHidden(true)
                if series == .upload {
                    HStack(spacing: 2) {
                        Rectangle().frame(width: 4, height: 2)
                        Rectangle().frame(width: 4, height: 2)
                    }
                    .foregroundStyle(series.color(colorScheme))
                    .accessibilityHidden(true)
                }
                Text(series.title).font(.caption.weight(.medium)).foregroundStyle(Ink.secondary)
            }
            Text(Self.figure(value)).foregroundStyle(Ink.secondary).monospacedDigit().fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(series.title)
        .accessibilityAddTraits([.isStaticText, .updatesFrequently])
        .accessibilityValue(value.map(DisplayFormat.spokenRate) ?? String(localized: "No data yet"))
    }

    /// The rate with its number set large and the unit small, wherever the language puts the unit.
    private static func figure(_ value: Double?) -> AttributedString {
        guard let value else {
            var dash = AttributedString("\u{2013}")
            dash.font = .system(size: 28, weight: .semibold, design: .rounded)
            return dash
        }
        let parts = DisplayFormat.rateParts(value)
        var text = AttributedString(parts.text)
        text.font = .callout.weight(.medium)
        if let number = parts.number, let range = Range(number, in: text) {
            text[range].font = .system(size: 28, weight: .semibold, design: .rounded)
            text[range].foregroundColor = .primary
        }
        return text
    }

    // MARK: Plot

    @ViewBuilder
    private func plot(download: ThroughputCurve, upload: ThroughputCurve, size: CGSize, animated: Bool, descriptor: GraphDescriptor) -> some View {
        let span = Double(window.rawValue)
        let lastTime = download.times.last ?? 0
        // While scrolling, the right edge starts one sample back and the newest sample slides in.
        let end = animated ? max(lastTime - Self.sampleInterval(samples), download.times.first ?? 0) : lastTime
        let start = end - span
        let visiblePeak = max(download.peak(in: start...lastTime)?.value ?? 0, upload.peak(in: start...lastTime)?.value ?? 0)
        let top = scale.update(peak: visiblePeak, now: samples.last?.date ?? Date())
        let plotRect = CGRect(x: 0, y: axisHeight, width: size.width, height: size.height - 2 * axisHeight)
        let x: (Double) -> CGFloat = { plotRect.maxX - CGFloat((end - $0) / span) * plotRect.width }
        let y: (Double) -> CGFloat = { plotRect.maxY - CGFloat(min($0 / top, 1.04)) * plotRect.height }
        let hoverTime = cursor?.date.timeIntervalSince(download.reference) ?? hoverX.flatMap { position -> Double? in
            download.nearestTime(to: end - Double((plotRect.maxX - position) / plotRect.width) * span)
        }.flatMap { $0 >= start && $0 <= end ? $0 : nil }
        let idle = visiblePeak < 1
        let dark = colorScheme == .dark
        let bold = contrast == .increased
        let plain = reduceTransparency || bold

        ZStack {
            GraphGrid(plotRect: plotRect, top: top, span: span, pausedAt: snapshot?.last?.date).equatable()

            ThroughputLayerView(model: .init(
                download: download, upload: upload, end: end, target: lastTime, span: span, top: top,
                plotRect: plotRect, dark: dark, plain: plain, bold: bold, showsLeadingEdge: hoverTime == nil && !idle,
                key: [lastTime, end, span, top, dark ? 1 : 0, plain ? 1 : 0, bold ? 1 : 0, hoverTime == nil ? 0 : 1, download.reference.timeIntervalSinceReferenceDate]))
            .accessibilityLabel(descriptor.title)
            .accessibilityAddTraits(.updatesFrequently)
            .accessibilityValue(cursor.map { sample in
                let time = sample.date.formatted(.dateTime.hour().minute().second())
                let rates = String(localized: "Download \(DisplayFormat.spokenRate(sample.rx)), upload \(DisplayFormat.spokenRate(sample.tx))")
                return String(localized: "\(time): \(rates)")
            } ?? descriptor.summary)
            .accessibilityHint("Use the left and right arrow keys to pause and inspect samples.")
            .accessibilityChartDescriptor(descriptor)

            // Pointer and keyboard share one sample inspection rule.
            if let hoverTime {
                Canvas { context, _ in
                    var rule = Path()
                    rule.move(to: CGPoint(x: x(hoverTime), y: plotRect.minY - 6))
                    rule.addLine(to: CGPoint(x: x(hoverTime), y: plotRect.maxY))
                    context.stroke(rule, with: .color(.primary), lineWidth: 1)
                    for (curve, series) in [(upload, TrafficSeries.upload), (download, TrafficSeries.download)] {
                        let point = CGPoint(x: x(hoverTime), y: y(curve.value(at: hoverTime)))
                        let rect = CGRect(x: point.x - 4.5, y: point.y - 4.5, width: 9, height: 9)
                        let marker = series == .upload ? Path(rect) : Path(ellipseIn: rect)
                        context.fill(marker, with: .color(series.color(colorScheme)))
                        context.stroke(marker, with: .color(dark ? .black : .white), lineWidth: 1.5)
                    }
                }
                .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .topLeading) {
            if let hoverTime {
                let position = x(hoverTime)
                callout(date: download.reference.addingTimeInterval(hoverTime),
                        rx: download.value(at: hoverTime), tx: upload.value(at: hoverTime))
                    .fixedSize()
                    .accessibilityHidden(true)
                    .alignmentGuide(.leading) { dimensions in
                        // Sit beside the rule, flipping sides near the right edge.
                        return position + dimensions.width + 12 > size.width ? dimensions.width + 10 - position : -(position + 10)
                    }
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .bottom) {
            if samples.count < 2 || idle {
                Text(samples.count < 2 ? String(localized: "Measuring\u{2026}") : window.idleCaption)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.primary)
                    .padding(.bottom, 34)
            }
        }
    }

    private func callout(date: Date, rx: Double, tx: Double) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(date, format: .dateTime.hour().minute().second())
                .font(.caption2).foregroundStyle(Ink.secondary)
            ForEach(TrafficSeries.allCases, id: \.self) { series in
                HStack(spacing: 5) {
                    Image(systemName: series.symbol).font(.caption2.weight(.bold)).foregroundStyle(series.color(colorScheme))
                    Text(verbatim: DisplayFormat.rate(series == .download ? rx : tx))
                }
            }
        }
        .font(.caption.weight(.medium))
        .monospacedDigit()
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(reduceTransparency || contrast == .increased ? AnyShapeStyle(Color(nsColor: .windowBackgroundColor)) : AnyShapeStyle(.regularMaterial), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator.opacity(0.6)))
        .shadow(color: .black.opacity(0.15), radius: 6, y: 2)
    }

    /// Axis label for a point `seconds` before now: "−45 sec", "−3.75 min".
    static func ago(_ seconds: Double) -> String {
        let measurement = seconds < 120 ? Measurement(value: -seconds, unit: UnitDuration.seconds)
            : Measurement(value: -seconds / 60, unit: UnitDuration.minutes)
        return measurement.formatted(.measurement(width: .abbreviated, usage: .asProvided,
                                                  numberFormatStyle: .number.precision(.fractionLength(0...2))))
    }

    /// Typical spacing of the newest samples: 1 s with a window open, 2 s without.
    private static func sampleInterval(_ samples: [RateSample]) -> Double {
        guard samples.count > 1 else { return 1 }
        let last = samples[samples.count - 1].date.timeIntervalSince(samples[samples.count - 2].date)
        return min(max(last, 0.5), 3)
    }
}

/// Hairlines, their values and the time marks. Redrawn only when the scale or window changes.
private struct GraphGrid: View, Equatable {
    var plotRect: CGRect
    var top: Double
    var span: Double
    var pausedAt: Date?

    // Plain shapes and text: a Canvas here keeps a GPU surface alive for a handful of static lines.
    var body: some View {
        ZStack(alignment: .topLeading) {
            Path { path in
                for fraction in [0.5, 1.0] {
                    path.move(to: CGPoint(x: plotRect.minX, y: lineY(fraction)))
                    path.addLine(to: CGPoint(x: plotRect.maxX, y: lineY(fraction)))
                }
            }
            .stroke(.primary.opacity(0.08), style: StrokeStyle(lineWidth: 1, dash: [2, 4]))
            Path { path in
                path.move(to: CGPoint(x: plotRect.minX, y: plotRect.maxY + 0.5))
                path.addLine(to: CGPoint(x: plotRect.maxX, y: plotRect.maxY + 0.5))
            }
            .stroke(.primary.opacity(0.08), lineWidth: 1)

            ForEach([0.5, 1.0], id: \.self) { fraction in
                Text(verbatim: DisplayFormat.rate(top * fraction))
                    .font(.caption2.monospacedDigit()).foregroundStyle(Ink.secondary)
                    .fixedSize()
                    .frame(width: plotRect.width, height: plotRect.minY, alignment: .bottomLeading)
                    .offset(x: plotRect.minX + 2, y: lineY(fraction) - plotRect.minY)
            }
            ForEach(plotRect.width / plotRect.minY > (pausedAt == nil ? 24 : 32) ? [1, 2, 3] : [2], id: \.self) { quarter in
                Text(verbatim: ThroughputGraph.ago(span * Double(quarter) / 4))
                    .font(.caption2.monospacedDigit()).foregroundStyle(Ink.secondary)
                    .fixedSize()
                    .frame(width: plotRect.width / 4, alignment: .center)
                    .offset(x: plotRect.maxX - plotRect.width * CGFloat(quarter) / 4 - plotRect.width / 8, y: plotRect.maxY + 4)
            }
            Group {
                if let pausedAt { Text(pausedAt, format: .dateTime.hour().minute().second()) }
                else { Text("now") }
            }
            .font(.caption2).foregroundStyle(Ink.secondary)
            .fixedSize()
            .frame(width: plotRect.width / 8, alignment: .trailing)
            .offset(x: plotRect.maxX - plotRect.width / 8, y: plotRect.maxY + 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityHidden(true)
    }

    private func lineY(_ fraction: Double) -> CGFloat {
        plotRect.maxY - CGFloat(fraction) * plotRect.height
    }
}

/// The curves for the samples last drawn, kept while the pointer or the cursor moves over the plot.
@MainActor
private final class CurveCache {
    private var key: (count: Int, first: Date?, last: Date?)?
    private var cached = (ThroughputCurve(samples: [], reference: .distantPast) { $0.rx },
                          ThroughputCurve(samples: [], reference: .distantPast) { $0.tx })

    /// Samples are only appended and trimmed at the front, so their count and ends identify them.
    func curves(for samples: [RateSample]) -> (download: ThroughputCurve, upload: ThroughputCurve) {
        let key = (samples.count, samples.first?.date, samples.last?.date)
        if let old = self.key, old == key { return cached }
        let reference = samples.first?.date ?? Date()
        self.key = key
        cached = (ThroughputCurve(samples: samples, reference: reference) { $0.rx },
                  ThroughputCurve(samples: samples, reference: reference) { $0.tx })
        return cached
    }
}

/// The same curves at row size, for the popover and the sidebar.
struct ThroughputSparkline: View {
    var samples: [RateSample]
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    /// Set on a selected list row, where the series colours would sink into the highlight.
    @Environment(\.backgroundProminence) private var backgroundProminence

    private static let span = 60.0

    var body: some View {
        // The minute shown, and the sample before it so the line reaches the left edge.
        let cutoff = (samples.last?.date ?? Date()).addingTimeInterval(-Self.span)
        let shown = Array(samples[(samples.lastIndex { $0.date < cutoff } ?? samples.startIndex)...])
        let reference = shown.first?.date ?? Date()
        let download = ThroughputCurve(samples: shown, reference: reference) { $0.rx }
        let upload = ThroughputCurve(samples: shown, reference: reference) { $0.tx }
        let onSelection = backgroundProminence == .increased
        let downloadColor = onSelection ? Color.white : TrafficSeries.download.color(colorScheme)
        let uploadColor = onSelection ? Color.white : TrafficSeries.upload.color(colorScheme)
        // Shapes rather than a Canvas: a Canvas per row holds on to a large GPU surface.
        GeometryReader { geometry in
            let size = geometry.size
            let end = download.times.last ?? 0
            let start = end - Self.span
            let peak = max(download.peak(in: start...end)?.value ?? 0, upload.peak(in: start...end)?.value ?? 0)
            let top = max(peak, 1024) * 1.1
            let x: (Double) -> CGFloat = { size.width - CGFloat((end - $0) / Self.span) * size.width }
            let y: (Double) -> CGFloat = { size.height - 1 - CGFloat($0 / top) * (size.height - 2) }
            let line = download.times.count > 1 ? download.line(from: start, to: end, x: x, y: y) : Path()
            ZStack {
                Path { path in
                    path.move(to: CGPoint(x: 0, y: size.height - 0.5))
                    path.addLine(to: CGPoint(x: size.width, y: size.height - 0.5))
                }
                .stroke(.primary.opacity(0.08), lineWidth: 1)
                if !line.isEmpty {
                    if !onSelection && !reduceTransparency && contrast != .increased {
                        Path { path in
                            path.addPath(line)
                            path.addLine(to: CGPoint(x: size.width, y: size.height))
                            path.addLine(to: CGPoint(x: line.boundingRect.minX, y: size.height))
                            path.closeSubpath()
                        }
                        .fill(LinearGradient(colors: [downloadColor.opacity(0.10), downloadColor.opacity(0)], startPoint: .top, endPoint: .bottom))
                    }
                    upload.line(from: start, to: end, x: x, y: y)
                        .stroke(uploadColor, style: StrokeStyle(lineWidth: 1, lineJoin: .round, dash: [3, 2]))
                    line.stroke(downloadColor, style: StrokeStyle(lineWidth: 1.25, lineJoin: .round))
                }
            }
        }
        .clipped()
        // The rates next to it are already spoken.
        .accessibilityHidden(true)
    }
}

/// Audio graph and data table for VoiceOver.
private struct GraphDescriptor: AXChartDescriptorRepresentable {
    let points: [RateSample]
    let window: ThroughputGraph.Window
    let peak: Double
    let title: String

    init(samples: [RateSample], window: ThroughputGraph.Window, paused: Bool = false) {
        self.window = window
        let latest = samples.last?.date ?? Date()
        title = paused
            ? String(localized: "\(window.accessibilityLabel), paused at \(latest.formatted(.dateTime.hour().minute().second()))")
            : window.accessibilityLabel
        points = samples.filter { latest.timeIntervalSince($0.date) <= Double(window.rawValue) }
        peak = points.lazy.map(\.rx).max() ?? 0
    }

    var summary: String {
        guard let last = points.last else { return String(localized: "No data yet") }
        return String(localized: "Download \(DisplayFormat.spokenRate(last.rx)), upload \(DisplayFormat.spokenRate(last.tx)). Peak download \(DisplayFormat.spokenRate(peak)).")
    }

    // SwiftUI retains the descriptor across samples, including the initial empty plot.
    func updateChartDescriptor(_ descriptor: AXChartDescriptor) {
        let current = makeChartDescriptor()
        descriptor.summary = current.summary
        descriptor.xAxis = current.xAxis
        descriptor.yAxis = current.yAxis
        descriptor.series = current.series
    }

    func makeChartDescriptor() -> AXChartDescriptor {
        let latest = points.last?.date ?? Date()
        let top = max(1, peak, points.lazy.map(\.tx).max() ?? 0)
        let xAxis = AXNumericDataAxisDescriptor(title: String(localized: "Time"),
                                                range: -Double(window.rawValue)...0, gridlinePositions: []) {
            Duration.seconds($0.rounded()).formatted(.units(allowed: [.seconds], width: .wide))
        }
        let yAxis = AXNumericDataAxisDescriptor(title: String(localized: "Rate"),
                                                range: 0...top, gridlinePositions: [], valueDescriptionProvider: DisplayFormat.spokenRate)
        func series(_ kind: TrafficSeries, _ value: (RateSample) -> Double) -> AXDataSeriesDescriptor {
            AXDataSeriesDescriptor(name: kind.title, isContinuous: true, dataPoints: points.map {
                AXDataPoint(x: $0.date.timeIntervalSince(latest), y: value($0))
            })
        }
        return AXChartDescriptor(title: String(localized: "Throughput"), summary: title + ". " + summary,
                                 xAxis: xAxis, yAxis: yAxis, additionalAxes: [],
                                 series: [series(.download) { $0.rx }, series(.upload) { $0.tx }])
    }
}
