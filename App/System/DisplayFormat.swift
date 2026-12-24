import Foundation
import OxtunKit

/// Numbers as the user's language and region write them.
enum DisplayFormat {
    private static let byteStyle = ByteCountFormatStyle(style: .binary, allowedUnits: .all, spellsOutZero: false)

    /// "42.8 MB".
    static func bytes(_ count: UInt64) -> String {
        Int64(clamping: count).formatted(byteStyle)
    }

    /// Match the binary scale and precision of the readout, with localized unit names.
    static func spokenBytes(_ count: UInt64) -> String {
        let bytes = Int64(clamping: count)
        let formatted = bytes.formatted(byteStyle.attributed)
        let scales: [AttributeScopes.FoundationAttributes.ByteCountAttribute.Unit] = [.byte, .kb, .mb, .gb, .tb, .pb]
        let units: [UnitInformationStorage] = [.bytes, .kilobytes, .megabytes, .gigabytes, .terabytes, .petabytes]
        let index = formatted.runs.compactMap { run -> Int? in
            guard case .unit(let unit) = run.byteCount else { return nil }
            return scales.firstIndex(of: unit)
        }.first ?? 0
        let value = Double(bytes) / pow(1024, Double(index))
        let digits = min(2, max(0, index - 1))
        return Measurement(value: value, unit: units[index]).formatted(
            .measurement(width: .wide, usage: .asProvided, numberFormatStyle: .number.precision(.fractionLength(0...digits))))
    }

    static func spokenRate(_ rate: Double) -> String {
        String(localized: "\(spokenBytes(amount(rate))) per second",
               comment: "VoiceOver rate in the menu bar, dashboard and audio graph. The placeholder is a data amount in words, such as 986 kilobytes.")
    }

    /// "1.2 MB/s".
    static func rate(_ bytesPerSecond: Double) -> String {
        rate(amount: amount(bytesPerSecond))
    }

    /// The rate with the range of its number, so a view can set the figure larger than the unit.
    static func rateParts(_ bytesPerSecond: Double) -> (text: String, number: Range<String.Index>?) {
        let attributed = Int64(amount(bytesPerSecond)).formatted(byteStyle.attributed)
        var number = ""
        for run in attributed.runs where run.byteCount == .value {
            number += String(attributed[run.range].characters)
        }
        let text = rate(amount: UInt64(amount(bytesPerSecond)))
        return (text, number.isEmpty ? nil : text.range(of: number))
    }

    /// "xTIBA5rb…": enough of a public key to tell peers apart.
    static func shortKey(_ key: WGKey) -> String { key.base64.prefix(8) + "\u{2026}" }

    /// "8 seconds ago".
    static func age(seconds: UInt64) -> String {
        Date.now.addingTimeInterval(-Double(seconds)).formatted(.relative(presentation: .named, unitsStyle: .wide))
    }

    /// "1 hr, 24 min"; seconds only matter in the first minute.
    static func duration(seconds: Int, spoken: Bool = false) -> String {
        let units: Set<Duration.UnitsFormatStyle.Unit> = seconds < 60 ? [.seconds] : [.days, .hours, .minutes]
        return Duration.seconds(max(0, seconds)).formatted(.units(allowed: units, width: spoken ? .wide : .abbreviated, maximumUnitCount: 2))
    }

    private static func amount(_ bytesPerSecond: Double) -> UInt64 {
        UInt64(bytesPerSecond.isFinite ? min(max(0, bytesPerSecond), 1e18) : 0)
    }

    private static func rate(amount: UInt64) -> String {
        String(localized: "\(bytes(amount))/s",
               comment: "A transfer rate, in the menu bar menu and beside the graph in the main window. The placeholder is an amount of data such as \u{201C}1.2 MB\u{201D}; \u{201C}/s\u{201D} means per second.")
    }
}
