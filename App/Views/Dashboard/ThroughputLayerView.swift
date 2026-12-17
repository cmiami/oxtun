import AppKit
import QuartzCore
import SwiftUI

/// The curves of the throughput graph as Core Animation layers.
///
/// Paths are rebuilt once per sample. Between samples the render server slides
/// the layer left, so the app itself does no per-frame work.
struct ThroughputLayerView: NSViewRepresentable {
    struct Model {
        var download: ThroughputCurve
        var upload: ThroughputCurve
        /// Curve time at the right edge when this model is applied.
        var end: Double
        /// Curve time the right edge scrolls to; equal to `end` when not animating.
        var target: Double
        var span: Double
        var top: Double
        var plotRect: CGRect
        var dark: Bool
        var plain: Bool
        var bold: Bool
        var showsLeadingEdge: Bool
        /// Changes whenever the layers have to be rebuilt.
        var key: [Double]
    }

    var model: Model

    func makeNSView(context: Context) -> ThroughputLayerNSView { ThroughputLayerNSView() }

    func updateNSView(_ view: ThroughputLayerNSView, context: Context) {
        view.apply(model)
    }
}

final class ThroughputLayerNSView: NSView {
    private struct SeriesLayers {
        let fill = CAGradientLayer()
        let fillMask = CAShapeLayer()
        let line = CAShapeLayer()
        let dot = CALayer()
    }

    private let clip = CALayer()
    private let scroll = CALayer()
    private let peakRing = CAShapeLayer()
    private let series: [TrafficSeries: SeriesLayers] = [.download: SeriesLayers(), .upload: SeriesLayers()]
    private var model: ThroughputLayerView.Model?
    private var builtKey: [Double] = []
    private var builtSize = CGSize.zero

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        wantsLayer = true
        guard let root = layer else { return }
        clip.masksToBounds = true
        clip.addSublayer(scroll)
        root.addSublayer(clip)
        for kind in [TrafficSeries.upload, .download] {
            guard let layers = series[kind] else { continue }
            layers.fill.mask = layers.fillMask
            layers.fill.startPoint = CGPoint(x: 0.5, y: 0)
            layers.fill.endPoint = CGPoint(x: 0.5, y: 1)
            layers.line.fillColor = nil
            layers.line.lineCap = .round
            layers.line.lineJoin = .round
            if kind == .upload { layers.line.lineDashPattern = [5, 4] }
            scroll.insertSublayer(layers.fill, at: 0)
            scroll.addSublayer(layers.line)
            layers.dot.bounds = CGRect(x: 0, y: 0, width: 6, height: 6)
            layers.dot.cornerRadius = kind == .download ? 3 : 0
            root.addSublayer(layers.dot)
        }
        peakRing.fillColor = nil
        peakRing.lineWidth = 1.5
        scroll.addSublayer(peakRing)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    func apply(_ model: ThroughputLayerView.Model) {
        self.model = model
        rebuildIfNeeded()
    }

    override func layout() {
        super.layout()
        rebuildIfNeeded()
    }

    private func rebuildIfNeeded() {
        guard let model, bounds.width > 0 else { return }
        guard model.key != builtKey || bounds.size != builtSize else { return }
        builtKey = model.key
        builtSize = bounds.size

        let plot = model.plotRect
        let end = model.end
        let x: (Double) -> CGFloat = { plot.maxX - CGFloat((end - $0) / model.span) * plot.width }
        let y: (Double) -> CGFloat = { plot.maxY - CGFloat(min($0 / model.top, 1.04)) * plot.height }
        let travel = x(model.target) - x(end)
        let duration = model.target - end

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        clip.frame = bounds
        scroll.removeAnimation(forKey: "scroll")
        // Setting a frame on a transformed layer compensates for the transform, which would leave the curve a sample behind.
        scroll.setAffineTransform(.identity)
        scroll.frame = bounds

        for (kind, layers) in series {
            let curve = kind == .download ? model.download : model.upload
            let color = kind.nsColor(dark: model.dark)
            let line = curve.line(from: end - model.span, to: model.target, x: x, y: y)
            let lineBounds = line.boundingRect
            layers.line.path = line.cgPath
            layers.line.strokeColor = color.cgColor
            layers.line.lineWidth = model.bold ? 2.5 : 1.5
            layers.fill.isHidden = model.plain

            // The fill is a vertical gradient cut to the area under the line.
            let fillTop = min(lineBounds.isNull ? plot.maxY : lineBounds.minY, plot.maxY - 24)
            let fillFrame = CGRect(x: plot.minX, y: fillTop, width: plot.width + travel + 2, height: plot.maxY - fillTop)
            var area = line
            if !line.isEmpty {
                area.addLine(to: CGPoint(x: x(model.target), y: plot.maxY))
                area.addLine(to: CGPoint(x: lineBounds.minX, y: plot.maxY))
                area.closeSubpath()
            }
            layers.fill.frame = fillFrame
            layers.fill.colors = [color.withAlphaComponent(0.10).cgColor, color.withAlphaComponent(0).cgColor]
            layers.fillMask.frame = layers.fill.bounds
            layers.fillMask.path = area.offsetBy(dx: -fillFrame.minX, dy: -fillFrame.minY).cgPath

            // Leading edge: the live value riding the curve as it scrolls in.
            let visible = model.showsLeadingEdge && !curve.isEmpty
            layers.dot.isHidden = !visible
            layers.dot.backgroundColor = color.cgColor
            let finalPoint = CGPoint(x: plot.maxX - 4, y: y(curve.value(at: model.target)))
            layers.dot.removeAnimation(forKey: "ride")
            layers.dot.position = finalPoint
            if visible, duration > 0 {
                let steps = 12
                let ride = CAKeyframeAnimation(keyPath: "position.y")
                ride.values = (0...steps).map { y(curve.value(at: end + duration * Double($0) / Double(steps))) }
                ride.duration = duration
                ride.calculationMode = .linear
                layers.dot.add(ride, forKey: "ride")
            }
        }

        if let peak = model.download.peak(in: (end - model.span)...model.target), peak.value > 0 {
            let center = CGPoint(x: x(peak.time), y: y(peak.value))
            peakRing.path = CGPath(ellipseIn: CGRect(x: center.x - 3.5, y: center.y - 3.5, width: 7, height: 7), transform: nil)
            peakRing.strokeColor = TrafficSeries.download.nsColor(dark: model.dark).cgColor
            peakRing.isHidden = false
        } else {
            peakRing.isHidden = true
        }

        if duration > 0 {
            // The model value is the resting position, so a late sample leaves the curve parked, not snapped back.
            scroll.setAffineTransform(CGAffineTransform(translationX: -travel, y: 0))
            let slide = CABasicAnimation(keyPath: "transform.translation.x")
            slide.fromValue = 0
            slide.toValue = -travel
            slide.duration = duration
            slide.timingFunction = CAMediaTimingFunction(name: .linear)
            scroll.add(slide, forKey: "scroll")
        } else {
            scroll.setAffineTransform(.identity)
        }
        CATransaction.commit()
    }
}
