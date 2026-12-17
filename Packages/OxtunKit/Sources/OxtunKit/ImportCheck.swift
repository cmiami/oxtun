import Foundation

/// Why a tunnel name is not acceptable.
public enum TunnelNameProblem: Equatable, Sendable {
    case empty
    /// More than `TunnelConfig.maximumNameLength` characters.
    case tooLong
    case surroundingWhitespace
    /// Starts with "-" (reads as a command-line option) or "." (hidden file).
    case forbiddenFirstCharacter
    case forbiddenCharacter(codePoint: UInt32)
}

extension TunnelConfig {
    public static let maximumNameLength = 64

    /// The rule for tunnel names, shared by the app and the CLI:
    /// 1 to 64 characters; no whitespace at either end; not starting with "-" or ".";
    /// no control characters, Unicode line separators or invisible format characters (bidi
    /// controls among them), except U+200C and U+200D, which Persian text and emoji
    /// sequences need; and none of `/ \ : $ " '` or the backtick.
    public static func nameProblem(_ name: String) -> TunnelNameProblem? {
        guard let first = name.unicodeScalars.first, let last = name.unicodeScalars.last else { return .empty }
        for scalar in name.unicodeScalars where isForbiddenInName(scalar) {
            return .forbiddenCharacter(codePoint: scalar.value)
        }
        if first.properties.isWhitespace || last.properties.isWhitespace { return .surroundingWhitespace }
        if first == "-" || first == "." { return .forbiddenFirstCharacter }
        if name.count > maximumNameLength { return .tooLong }
        return nil
    }

    public static func isValidName(_ name: String) -> Bool {
        nameProblem(name) == nil
    }

    /// The closest valid name: forbidden characters removed, ends trimmed, cut to length.
    /// Falls back to "Tunnel" when nothing usable is left.
    public static func sanitizedName(_ name: String) -> String {
        var scalars = name.unicodeScalars.filter { !isForbiddenInName($0) }
        while let first = scalars.first, first.properties.isWhitespace || first == "-" || first == "." {
            scalars.removeFirst()
        }
        var result = String(String.UnicodeScalarView(scalars))
        result = String(result.prefix(maximumNameLength))
        while let last = result.unicodeScalars.last, last.properties.isWhitespace {
            result.unicodeScalars.removeLast()
        }
        return isValidName(result) ? result : "Tunnel"
    }

    private static func isForbiddenInName(_ scalar: Unicode.Scalar) -> Bool {
        if scalar == "\u{200C}" || scalar == "\u{200D}" { return false }
        if scalar == "\t" || TextSafety.isForbidden(scalar) { return true }
        return "/\\:$\"'`".unicodeScalars.contains(scalar)
    }
}

/// The verdict on wg-quick text someone wants to import or save.
public struct ImportCheck: Equatable, Sendable {
    /// The parsed tunnel; nil when the text could not be read.
    public var config: TunnelConfig?
    /// Everything found: the name, the text (ignored keys, hooks, `Table`) and the
    /// config itself (`validate`). Errors first, then in the order found.
    public var issues: [ConfigIssue]

    public init(config: TunnelConfig?, issues: [ConfigIssue]) {
        self.config = config
        self.issues = issues
    }

    public var errors: [ConfigIssue] { issues.filter { $0.severity == .error } }
    public var warnings: [ConfigIssue] { issues.filter { $0.severity == .warning } }

    /// Whether the tunnel may be imported or saved: it parsed and nothing is an error.
    public var canSave: Bool { config != nil && errors.isEmpty }
}

extension TunnelConfig {
    /// The one call to make before importing or saving a tunnel. Checks the name, reads
    /// the text and validates the result; block the save unless `canSave`.
    public static func importCheck(wgQuick text: String, name: String, localNetworks: [IPCIDR] = []) -> ImportCheck {
        var issues: [ConfigIssue] = []
        if let problem = nameProblem(name) {
            issues.append(ConfigIssue(id: "name.invalid", severity: .error, message: nameMessage(problem),
                                      code: .invalidName(problem)))
        }

        var config: TunnelConfig?
        do {
            let parsed = try TunnelConfig.parse(wgQuick: text, name: name)
            config = parsed.config
            issues += parsed.notes
            issues += parsed.config.validate(localNetworks: localNetworks)
        } catch {
            issues.append(ConfigIssue(id: "syntax", severity: .error, message: error.message,
                                      code: .syntax(error.code), line: error.line))
        }

        let ordered = issues.filter { $0.severity == .error } + issues.filter { $0.severity == .warning }
        return ImportCheck(config: config, issues: ordered)
    }

    private static func nameMessage(_ problem: TunnelNameProblem) -> String {
        switch problem {
        case .empty:
            return "The tunnel needs a name."
        case .tooLong:
            return "The tunnel name is longer than \(maximumNameLength) characters."
        case .surroundingWhitespace:
            return "The tunnel name must not start or end with a space."
        case .forbiddenFirstCharacter:
            return "The tunnel name must not start with '-' or '.'."
        case let .forbiddenCharacter(codePoint):
            let shown = Unicode.Scalar(codePoint).map { TextSafety.isForbidden($0) || $0 == "\t" ? "" : " '\($0)'" } ?? ""
            return "The tunnel name contains a character that is not allowed:\(shown) (U+\(String(codePoint, radix: 16, uppercase: true))). Names cannot contain / \\ : $ quotes, backticks or control characters."
        }
    }
}
