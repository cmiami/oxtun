import Foundation
import Testing
import OxtunKit
@testable import OxtunCLI

@Suite struct ArgumentTests {
    private func parse(_ arguments: String...) throws -> Invocation { try ArgumentParser.parse(arguments) }

    @Test func commands() throws {
        #expect(try parse("list").command == .list)
        #expect(try parse("ls").command == .list)
        #expect(try parse("status").command == .status(nil))
        #expect(try parse("status", "home").command == .status("home"))
        #expect(try parse("up", "home").command == .up("home", wait: nil))
        #expect(try parse("down", "home").command == .down("home"))
        #expect(try parse("reconnect", "home").command == .reconnect("home"))
        #expect(try parse("diagnostics", "home").command == .diagnostics("home"))
        #expect(try parse("genkey").command == .genkey)
        #expect(try parse("pubkey").command == .pubkey)
        #expect(try parse("check", "a.conf").command == .check("a.conf"))
        #expect(try parse("check", "-").command == .check("-"))
        #expect(try parse("completions", "fish").command == .completions("fish"))
        #expect(try parse("--version").command == .version)
    }

    @Test func waitTakesItsValueOnlyInline() throws {
        #expect(try parse("up", "home", "--wait").command == .up("home", wait: 30))
        #expect(try parse("up", "--wait", "home").command == .up("home", wait: 30))
        #expect(try parse("up", "--wait=2.5", "home").command == .up("home", wait: 2.5))
        #expect(throws: UsageError.self) { try parse("up", "home", "--wait=soon") }
        #expect(throws: UsageError.self) { try parse("up", "home", "--wait=0") }
        #expect(throws: UsageError.self) { try parse("down", "home", "--wait") }
    }

    @Test func importOptions() throws {
        #expect(try parse("import", "a.conf").command == .importConfig(path: "a.conf", name: nil, replace: false))
        #expect(try parse("import", "--name", "office", "a.conf", "--replace").command
            == .importConfig(path: "a.conf", name: "office", replace: true))
        #expect(try parse("import", "--name=office", "-").command == .importConfig(path: "-", name: "office", replace: false))
        #expect(try parse("import", "--qr", "a.png").command == .importConfig(path: "a.png", name: nil, replace: false, qr: true))
        #expect(throws: UsageError.self) { try parse("import", "-") }
        #expect(throws: UsageError.self) { try parse("import", "a.conf", "--name") }
        #expect(throws: UsageError.self) { try parse("import") }
    }

    @Test func removeAndGlobals() throws {
        #expect(try parse("remove", "home").command == .remove("home", yes: false))
        #expect(try parse("rm", "-y", "home").command == .remove("home", yes: true))
        #expect(try parse("--json", "list", "--no-color") == Invocation(command: .list, json: true, noColor: true))
        #expect(try parse("list", "--json").json)
        // After "--", names may start with a dash.
        #expect(try parse("up", "--", "-odd").command == .up("-odd", wait: nil))
    }

    @Test func help() throws {
        #expect(try parse("--help").command == .help(nil))
        #expect(try parse("-h").command == .help(nil))
        #expect(try parse("help").command == .help(nil))
        #expect(try parse("help", "ls").command == .help("list"))
        #expect(try parse("up", "--help").command == .help("up"))
        #expect(try parse("rm", "-h").command == .help("remove"))
        for spec in CommandTable.commands where !spec.hidden {
            #expect(Help.text(for: spec.name).contains("Usage: oxtun \(spec.name)"))
            #expect(Help.text(for: nil).contains(spec.summary))
        }
    }

    @Test func usageErrors() {
        #expect(throws: UsageError(message: "missing command")) { try parse() }
        #expect(throws: UsageError(message: "unknown command 'frobnicate'")) { try parse("frobnicate") }
        #expect(throws: UsageError(message: "unknown option '--bogus'", command: "list")) { try parse("list", "--bogus") }
        #expect(throws: UsageError.self) { try parse("list", "extra") }
        #expect(throws: UsageError.self) { try parse("up") }
        #expect(throws: UsageError.self) { try parse("list", "--json=yes") }
        #expect(throws: UsageError.self) { try parse("completions", "tcsh") }
        #expect(throws: UsageError.self) { try parse("help", "nothing") }
    }

    @Test func valuesThatLookLikeOptionsAreRefused() throws {
        // A forgotten value must not swallow the next option as the tunnel's name.
        #expect(throws: UsageError.self) { try parse("import", "a.conf", "--name", "--replace") }
        #expect(throws: UsageError.self) { try parse("import", "--name", "-", "a.conf") }
        #expect(try parse("import", "a.conf", "--name=--replace").command
            == .importConfig(path: "a.conf", name: "--replace", replace: false))
    }

    @Test func nameResolution() throws {
        let tunnels = ["home", "home2", "Office", "lab-east", "lab-west"].map { Fixtures.tunnel($0) }
        func resolve(_ query: String, in tunnels: [TunnelSummary], exactOnly: Bool = false) -> String {
            do { return try TunnelNames.resolve(query, among: tunnels, exactOnly: exactOnly).name } catch {
                return "error: " + ((error as? CLIError)?.message ?? "")
            }
        }
        #expect(resolve("home", in: tunnels) == "home")
        #expect(resolve("HOME2", in: tunnels) == "home2")
        #expect(resolve("off", in: tunnels) == "Office")
        #expect(resolve("lab-w", in: tunnels) == "lab-west")
        let twins = ["home", "Home"].map { Fixtures.tunnel($0) }
        #expect(resolve("Home", in: twins) == "Home")
        #expect(resolve("lab", in: tunnels) == "error: 'lab' is ambiguous: lab-east, lab-west")
        #expect(resolve("HOME", in: twins) == "error: 'HOME' is ambiguous: Home, home")
        #expect(resolve("vpn", in: tunnels).hasPrefix("error: no tunnel matches 'vpn'. Tunnels: "))
        #expect(resolve("vpn", in: []) == "error: no tunnel matches 'vpn'. There are no tunnels.")

        // By identifier, in either letter case, even when a name looks like one.
        #expect(resolve(tunnels[3].id.uuidString, in: tunnels) == "lab-east")
        #expect(resolve(tunnels[3].id.uuidString.lowercased(), in: tunnels, exactOnly: true) == "lab-east")
        #expect(resolve(UUID().uuidString, in: tunnels).hasPrefix("error: no tunnel matches"))

        // Destructive commands: the whole name (any case) or nothing.
        #expect(resolve("OFFICE", in: tunnels, exactOnly: true) == "Office")
        #expect(resolve("home", in: tunnels, exactOnly: true) == "home")
        #expect(resolve("lab-w", in: tunnels, exactOnly: true)
            == "error: no tunnel is named 'lab-w'. This command needs the full name or the tunnel's identifier. Did you mean lab-west?")
        #expect(resolve("hom", in: tunnels, exactOnly: true).hasSuffix("Did you mean home, home2?"))
        #expect(resolve("vpn", in: tunnels, exactOnly: true).hasSuffix("identifier."))
    }

    @Test func printableText() {
        #expect(Terminal.printable("plain name-1 (ok) é 日本") == "plain name-1 (ok) é 日本")
        #expect(Terminal.printable("a\u{1B}[31mb\u{07}c\u{7F}d\u{9B}e") == "a\u{FFFD}[31mb\u{FFFD}c\u{FFFD}d\u{FFFD}e")
        #expect(Terminal.printable("x\u{202E}y\u{2066}z\u{2069}\u{2028}") == "x\u{FFFD}y\u{FFFD}z\u{FFFD}\u{FFFD}")
        // Bidi marks reorder neighbouring punctuation; joiners belong to emoji and some scripts.
        #expect(Terminal.printable("a\u{200E}b\u{200F}c\u{061C}d") == "a\u{FFFD}b\u{FFFD}c\u{FFFD}d")
        #expect(Terminal.printable("👩\u{200D}💻 \u{0646}\u{200C}\u{0645}") == "👩\u{200D}💻 \u{0646}\u{200C}\u{0645}")
        #expect(Terminal.printable("one\ntwo\r\tthree") == "one\u{FFFD}two\u{FFFD}\tthree")
        #expect(Terminal.printable("one\ntwo\r", multiline: true) == "one\ntwo\u{FFFD}")

    }
}
