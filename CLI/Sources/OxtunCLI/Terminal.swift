// Making text that did not originate in this tool safe to show in a terminal.

import Foundation

enum Terminal {
    /// Characters that can move the cursor, recolour, ring, or reorder what the
    /// reader sees: C0 and C1 controls, DEL, line and paragraph separators, and
    /// the bidirectional marks and embedding, override and isolate controls.
    private static func isHazard(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x00...0x1F, 0x7F...0x9F, 0x061C, 0x200E...0x200F, 0x2028...0x202E, 0x2066...0x2069: return true
        default: return false
        }
    }

    /// `text` with every hazard replaced by U+FFFD. Tabs survive; line feeds
    /// survive only when `multiline` (diagnostics, messages), never in a field
    /// such as a tunnel name, where one could forge a row of output.
    static func printable(_ text: String, multiline: Bool = false) -> String {
        var result = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            let keep = !isHazard(scalar) || scalar == "\t" || (multiline && scalar == "\n")
            result.append(keep ? scalar : "\u{FFFD}")
        }
        return String(result)
    }

    /// JSON text with the hazards its encoder leaves raw (DEL, C1, separators,
    /// bidi controls) written as \u escapes. They can only occur inside strings,
    /// so the document decodes to exactly the same values.
    static func escapingHazards(inJSON text: String) -> String {
        var result = ""
        for scalar in text.unicodeScalars {
            if isHazard(scalar) && scalar != "\n" {
                result += String(format: "\\u%04x", scalar.value)
            } else {
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }
}
