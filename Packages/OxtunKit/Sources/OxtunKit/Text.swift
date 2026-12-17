import Foundation

enum ASCII {
    /// Unsigned decimal made only of ASCII digits. `Int("+5")` succeeds, which config values must not.
    static func decimal<S: StringProtocol>(_ text: S) -> Int? {
        guard !text.isEmpty, text.unicodeScalars.count <= 9,
              text.unicodeScalars.allSatisfy({ $0.value >= 48 && $0.value <= 57 }) else { return nil }
        return Int(text)
    }

    /// Folds A-Z only. `String.lowercased()` also maps U+212A KELVIN SIGN to "k",
    /// which would let a look-alike spell a real key name.
    static func lowercased(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if scalar.value >= 65, scalar.value <= 90, let lower = Unicode.Scalar(scalar.value + 32) {
                scalars.append(lower)
            } else {
                scalars.append(scalar)
            }
        }
        return String(scalars)
    }

    static func isLetter(_ scalar: Unicode.Scalar) -> Bool {
        (scalar.value >= 65 && scalar.value <= 90) || (scalar.value >= 97 && scalar.value <= 122)
    }

    static func isDigit(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value >= 48 && scalar.value <= 57
    }

    static func isHexDigit(_ byte: UInt8) -> Bool {
        (byte >= 48 && byte <= 57) || (byte >= 65 && byte <= 70) || (byte >= 97 && byte <= 102)
    }
}

enum TextSafety {
    /// Control characters, invisible format characters (which include the bidi controls)
    /// and the Unicode line separators. Tab is the one control character configs may use.
    static func isForbidden(_ scalar: Unicode.Scalar) -> Bool {
        if scalar == "\t" { return false }
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator: return true
        default: return false
        }
    }
}

/// Makes user-supplied text safe to repeat in an error or warning.
enum Quoting {
    static let hidden = "(hidden)"

    /// Drops control characters and replaces any run of 16 or more base64, URL-safe base64
    /// or hex characters. That also hides long hostname labels: a vaguer message is the
    /// price of never printing half a key that was pasted onto the wrong line.
    static func value(_ text: String) -> String {
        var output = String.UnicodeScalarView()
        var run = String.UnicodeScalarView()
        func flush() {
            if run.count >= 16 {
                output.append(contentsOf: hidden.unicodeScalars)
            } else {
                output.append(contentsOf: run)
            }
            run = String.UnicodeScalarView()
        }
        for scalar in text.unicodeScalars {
            // Dropped characters do not end a run, so they cannot be used to split a key.
            if scalar == "\t" || TextSafety.isForbidden(scalar) { continue }
            if ASCII.isLetter(scalar) || ASCII.isDigit(scalar) || "+/=_-".unicodeScalars.contains(scalar) {
                run.append(scalar)
            } else {
                flush()
                output.append(scalar)
            }
        }
        flush()
        if output.count > 80 {
            output = String.UnicodeScalarView(output.prefix(80))
            output.append("\u{2026}")
        }
        return String(output)
    }

    /// An unrecognised key name is shown only when it is plainly a word. With nothing after
    /// the "=" the "name" may be the body of a key whose padding was taken for the separator.
    static func keyName(_ name: String, valueIsEmpty: Bool) -> String {
        let scalars = name.unicodeScalars
        guard !valueIsEmpty, !scalars.isEmpty else { return hidden }
        // Short names may carry digits ("H1", "Jmax2"); anything longer must be letters only.
        if scalars.count < 16, scalars.allSatisfy({ ASCII.isLetter($0) || ASCII.isDigit($0) }) { return name }
        if scalars.count <= 32, scalars.allSatisfy(ASCII.isLetter) { return name }
        return hidden
    }
}

enum Hostname {
    /// RFC 1123 labels (underscore also allowed), 253 characters at most, one trailing dot tolerated.
    static func isValid(_ text: String) -> Bool {
        var scalars = Array(text.unicodeScalars)
        if scalars.last == "." { scalars.removeLast() }
        guard !scalars.isEmpty, scalars.count <= 253 else { return false }
        for label in scalars.split(separator: ".", omittingEmptySubsequences: false) {
            guard (1...63).contains(label.count), label.first != "-", label.last != "-",
                  label.allSatisfy({ ASCII.isLetter($0) || ASCII.isDigit($0) || $0 == "-" || $0 == "_" }) else {
                return false
            }
        }
        return true
    }

    /// "1.2.3" or "999.1.1.1": looks like an IPv4 address, so it must be one.
    static func isDigitsAndDots(_ text: String) -> Bool {
        !text.isEmpty && text.unicodeScalars.allSatisfy { ASCII.isDigit($0) || $0 == "." }
    }
}
