import Foundation

public enum Redactor {
    public static let placeholder = "(redacted)"

    /// Replaces anything that looks like a WireGuard key with "(redacted)".
    ///
    /// Recognised forms of a 32-byte key:
    /// - 43 base64 characters followed by "=", also at the end of a longer base64 run;
    /// - the same without padding, when it stands alone as a 43-character token;
    /// - 64 hex digits, also inside a longer run such as "/keys/<hex>/revoke";
    /// - any of those in the URL-safe alphabet, with JSON-escaped "\/", or with
    ///   percent-encoded "+", "/" and "=";
    /// - a padded key broken in two by spaces or one line break.
    ///
    /// Trade-off: SHA-256 digests and the odd 43-character token are redacted too, because
    /// hiding too much in a diagnostics bundle is cheaper than leaking a key.
    /// Not detected: keys split into three or more pieces or by anything but whitespace,
    /// split keys without padding, and other encodings (base32, byte lists, double escaping).
    public static func redact(_ text: String) -> String {
        let input = Array(text.utf8)
        var output: [UInt8] = []
        output.reserveCapacity(input.count)
        let replacement = Array(placeholder.utf8)

        var index = 0
        while index < input.count {
            guard let run = Run(input, at: index) else {
                output.append(input[index])
                index += 1
                continue
            }
            if let span = keySpan(run, in: input) {
                output.append(contentsOf: input[index..<span.lowerBound])
                output.append(contentsOf: replacement)
                index = span.upperBound
            } else {
                output.append(contentsOf: input[index..<run.end])
                index = run.end
            }
        }
        return String(decoding: output, as: UTF8.self)
    }

    /// A maximal run of base64 characters, each possibly written as an escape.
    private struct Run {
        /// Characters mapped to the standard alphabet.
        var values: [UInt8] = []
        /// Byte offset at which each character starts.
        var offsets: [Int] = []
        var end: Int
        /// Bytes of the "=" (or "%3D") after the run, or 0.
        var paddingLength = 0

        init?(_ input: [UInt8], at start: Int) {
            var index = start
            while let (value, length) = Redactor.character(input, at: index) {
                values.append(value)
                offsets.append(index)
                index += length
            }
            guard !values.isEmpty else { return nil }
            end = index
            paddingLength = Redactor.padding(input, at: end) ?? 0
        }
    }

    private static func keySpan(_ run: Run, in input: [UInt8]) -> Range<Int>? {
        let count = run.values.count

        // Hex: exactly 64 digits, wherever they sit in the run ("-", "/" and letters after "f"
        // continue a run too). Checked first, because everything in the run before the span
        // returned is copied out as it is.
        var start = 0
        while start < count {
            var end = start
            while end < count, ASCII.isHexDigit(run.values[end]) { end += 1 }
            if end - start == 64 { return run.offsets[start]..<(end < count ? run.offsets[end] : run.end) }
            start = end + 1
        }
        // Padded: the terminator makes the last 43 characters a reliable candidate.
        if run.paddingLength > 0, count >= 43, decodes(run.values[(count - 43)...]) {
            return run.offsets[count - 43]..<(run.end + run.paddingLength)
        }
        // Unpadded: "/" is in the alphabet, so only a whole 43-character token counts,
        // or the tail of every long path would be eaten.
        if count == 43, run.paddingLength == 0, decodes(run.values[...], canonical: true) {
            return run.offsets[0]..<run.end
        }
        // Split in two by whitespace, e.g. wrapped by a mail client.
        if count >= 8, count <= 35, run.paddingLength == 0,
           let gap = whitespaceGap(input, at: run.end),
           let second = Run(input, at: run.end + gap),
           second.values.count == 43 - count, second.paddingLength > 0,
           decodes(run.values + second.values) {
            return run.offsets[0]..<(second.end + second.paddingLength)
        }
        return nil
    }

    /// Whether 43 base64 characters plus "=" decode to 32 bytes. `canonical` also requires the
    /// last character to carry only data bits, which rules out three in four random tokens.
    private static func decodes<C: Collection>(_ values: C, canonical: Bool = false) -> Bool where C.Element == UInt8 {
        guard values.count == 43 else { return false }
        var text = Data(values)
        text.append(UInt8(ascii: "="))
        guard let decoded = Data(base64Encoded: text), decoded.count == 32 else { return false }
        return !canonical || decoded.base64EncodedData() == text
    }

    private static func character(_ input: [UInt8], at index: Int) -> (value: UInt8, length: Int)? {
        guard index < input.count else { return nil }
        let byte = input[index]
        switch byte {
        case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
             UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "+"), UInt8(ascii: "/"):
            return (byte, 1)
        case UInt8(ascii: "-"):
            return (UInt8(ascii: "+"), 1)
        case UInt8(ascii: "_"):
            return (UInt8(ascii: "/"), 1)
        case UInt8(ascii: "\\"):
            if index + 1 < input.count, input[index + 1] == UInt8(ascii: "/") { return (UInt8(ascii: "/"), 2) }
            return nil
        case UInt8(ascii: "%"):
            switch percentEscape(input, at: index) {
            case "2B": return (UInt8(ascii: "+"), 3)
            case "2F": return (UInt8(ascii: "/"), 3)
            default: return nil
            }
        default:
            return nil
        }
    }

    private static func padding(_ input: [UInt8], at index: Int) -> Int? {
        guard index < input.count else { return nil }
        if input[index] == UInt8(ascii: "=") { return 1 }
        if input[index] == UInt8(ascii: "%"), percentEscape(input, at: index) == "3D" { return 3 }
        return nil
    }

    private static func percentEscape(_ input: [UInt8], at index: Int) -> String? {
        guard index + 2 < input.count else { return nil }
        return String(decoding: input[(index + 1)...(index + 2)], as: UTF8.self).uppercased()
    }

    /// Length of a run of spaces around at most one line break (real or written as "\n").
    private static func whitespaceGap(_ input: [UInt8], at start: Int) -> Int? {
        var index = start
        var breaks = 0
        while index < input.count, index - start < 12 {
            let byte = input[index]
            if byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t") {
                index += 1
            } else if byte == UInt8(ascii: "\r"), index + 1 < input.count, input[index + 1] == UInt8(ascii: "\n") {
                index += 2
                breaks += 1
            } else if byte == UInt8(ascii: "\n") || byte == UInt8(ascii: "\r") {
                index += 1
                breaks += 1
            } else if byte == UInt8(ascii: "\\"), index + 1 < input.count, input[index + 1] == UInt8(ascii: "n") {
                index += 2
                breaks += 1
            } else {
                break
            }
        }
        return index > start && breaks <= 1 ? index - start : nil
    }
}
