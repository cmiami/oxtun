import AppKit
import SwiftUI

/// Colours of the two traffic series. Blue and orange stay apart under the
/// common colour-vision deficiencies; each has a step for light and for dark.
enum TrafficSeries: CaseIterable {
    case download, upload

    var title: String { self == .download ? String(localized: "Download") : String(localized: "Upload") }
    var symbol: String { self == .download ? "arrow.down" : "arrow.up" }

    func nsColor(dark: Bool) -> NSColor {
        switch (self, dark) {
        case (.download, true): NSColor(srgbRed: 0.36, green: 0.71, blue: 1.00, alpha: 1)
        case (.download, false): NSColor(srgbRed: 0.07, green: 0.36, blue: 0.74, alpha: 1)
        case (.upload, true): NSColor(srgbRed: 1.00, green: 0.65, blue: 0.28, alpha: 1)
        case (.upload, false): NSColor(srgbRed: 0.68, green: 0.30, blue: 0.03, alpha: 1)
        }
    }

    func color(_ scheme: ColorScheme) -> Color { Color(nsColor: nsColor(dark: scheme == .dark)) }
}

/// A monotone cubic through rate samples: smooth, but never overshoots below
/// zero or above a peak the way Catmull-Rom would on bursty traffic.
struct ThroughputCurve {
    /// Seconds relative to `reference`.
    private(set) var times: [Double] = []
    private(set) var values: [Double] = []
    private var tangents: [Double] = []
    let reference: Date

    init(samples: [RateSample], reference: Date, value: (RateSample) -> Double) {
        self.reference = reference
        times.reserveCapacity(samples.count)
        values.reserveCapacity(samples.count)
        for sample in samples {
            let time = sample.date.timeIntervalSince(reference)
            // Strictly increasing times keep the segment maths well defined.
            if let last = times.last, time <= last { continue }
            times.append(time)
            values.append(value(sample))
        }
        tangents = Self.monotoneTangents(times, values)
    }

    var isEmpty: Bool { times.isEmpty }

    /// Fritsch-Carlson tangents.
    private static func monotoneTangents(_ x: [Double], _ y: [Double]) -> [Double] {
        let count = x.count
        guard count > 1 else { return [Double](repeating: 0, count: count) }
        var slopes = [Double](repeating: 0, count: count - 1)
        for i in 0..<(count - 1) { slopes[i] = (y[i + 1] - y[i]) / (x[i + 1] - x[i]) }
        var result = [Double](repeating: 0, count: count)
        result[0] = slopes[0]
        result[count - 1] = slopes[count - 2]
        for i in 1..<(count - 1) {
            result[i] = slopes[i - 1] * slopes[i] <= 0 ? 0 : (slopes[i - 1] + slopes[i]) / 2
        }
        for i in 0..<(count - 1) {
            if slopes[i] == 0 {
                result[i] = 0
                result[i + 1] = 0
                continue
            }
            let a = result[i] / slopes[i], b = result[i + 1] / slopes[i]
            let length = a * a + b * b
            if length > 9 {
                let scale = 3 / length.squareRoot()
                result[i] = scale * a * slopes[i]
                result[i + 1] = scale * b * slopes[i]
            }
        }
        return result
    }

    /// Index of the last sample at or before `time`.
    private func index(atOrBefore time: Double) -> Int? {
        guard let first = times.first, time >= first else { return nil }
        var low = 0, high = times.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if times[middle] <= time { low = middle } else { high = middle - 1 }
        }
        return low
    }

    /// The curve's value at `time`; flat before the first and after the last sample.
    func value(at time: Double) -> Double {
        guard let i = index(atOrBefore: time) else { return values.first ?? 0 }
        guard i < times.count - 1 else { return values[i] }
        let h = times[i + 1] - times[i]
        let t = (time - times[i]) / h
        let t2 = t * t, t3 = t2 * t
        return (2 * t3 - 3 * t2 + 1) * values[i] + (t3 - 2 * t2 + t) * h * tangents[i]
            + (-2 * t3 + 3 * t2) * values[i + 1] + (t3 - t2) * h * tangents[i + 1]
    }

    /// Largest sample in `range`, with its time.
    func peak(in range: ClosedRange<Double>) -> (time: Double, value: Double)? {
        var best: (time: Double, value: Double)?
        let start = index(atOrBefore: range.lowerBound) ?? 0
        for i in start..<times.count {
            if times[i] > range.upperBound { break }
            if times[i] >= range.lowerBound, values[i] > (best?.value ?? -1) { best = (times[i], values[i]) }
        }
        return best
    }

    /// Nearest sample time to `time`.
    func nearestTime(to time: Double) -> Double? {
        guard let i = index(atOrBefore: time) else { return times.first }
        if i < times.count - 1, times[i + 1] - time < time - times[i] { return times[i + 1] }
        return times[i]
    }

    /// The line from `start` to `end` (curve time), mapped through `x` and `y`.
    /// The curve is held flat past the newest sample so the leading edge never gaps.
    func line(from start: Double, to end: Double, x: (Double) -> CGFloat, y: (Double) -> CGFloat) -> Path {
        var path = Path()
        guard !times.isEmpty else { return path }
        let first = max(0, (index(atOrBefore: start) ?? 0))
        path.move(to: CGPoint(x: x(times[first]), y: y(values[first])))
        var i = first
        while i < times.count - 1, times[i] < end {
            let h = times[i + 1] - times[i]
            path.addCurve(
                to: CGPoint(x: x(times[i + 1]), y: y(values[i + 1])),
                control1: CGPoint(x: x(times[i] + h / 3), y: y(values[i] + tangents[i] * h / 3)),
                control2: CGPoint(x: x(times[i + 1] - h / 3), y: y(values[i + 1] - tangents[i + 1] * h / 3)))
            i += 1
        }
        if times[i] < end { path.addLine(to: CGPoint(x: x(end), y: y(values[i]))) }
        return path
    }
}

/// Picks axis tops that read as round numbers in the rate's own unit, and
/// holds them steady: grows at once, shrinks only after traffic stayed low.
@MainActor
final class GraphScale {
    private(set) var top = 1024.0
    private var lowSince: Date?

    static func niceCeiling(_ peak: Double) -> Double {
        var unit = 1024.0
        while peak >= unit * 1000 { unit *= 1024 }
        let steps: [Double] = [1, 2, 3, 4, 5, 8, 10, 20, 30, 40, 50, 80, 100, 200, 300, 400, 500, 800, 1024]
        return unit * (steps.first { $0 * unit >= peak * 1.12 } ?? 1024)
    }

    func update(peak: Double, now: Date) -> Double {
        let wanted = Self.niceCeiling(peak)
        if wanted > top {
            top = wanted
            lowSince = nil
        } else if wanted < top {
            if let since = lowSince {
                if now.timeIntervalSince(since) > 5 {
                    top = wanted
                    lowSince = nil
                }
            } else {
                lowSince = now
            }
        } else {
            lowSince = nil
        }
        return top
    }
}
