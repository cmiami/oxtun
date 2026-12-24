// Command table and argument parsing. The table also drives help and completions.

import Foundation
import OxtunKit

struct OptionSpec: Sendable {
    enum Value: Sendable, Equatable {
        case none
        /// `--name VALUE` or `--name=VALUE`.
        case required(String)
        /// `--wait` or `--wait=VALUE`; never consumes the next argument.
        case optional(String)
    }

    let name: String
    var short: String? = nil
    var value: Value = .none
    let help: String
}

struct CommandSpec: Sendable {
    enum Completion: Sendable { case none, tunnel, file, shell }

    let name: String
    var aliases: [String] = []
    var arguments: String = ""
    let summary: String
    var details: String = ""
    var options: [OptionSpec] = []
    var minArguments = 0
    var maxArguments = 0
    var completion: Completion = .none
    var hidden = false
}

enum CommandTable {
    static let globalOptions: [OptionSpec] = [
        OptionSpec(name: "--json", help: "Print machine-readable JSON"),
        OptionSpec(name: "--no-color", help: "Disable coloured output"),
        OptionSpec(name: "--help", short: "-h", help: "Show help"),
        OptionSpec(name: "--version", help: "Print the version"),
    ]

    static let commands: [CommandSpec] = [
        CommandSpec(name: "list", aliases: ["ls"], summary: "List tunnels",
                    details: "Shows every tunnel with its state, health, addresses, traffic and last handshake."),
        CommandSpec(name: "status", arguments: "[name]", summary: "Show tunnels in detail, peer by peer",
                    details: "Without a name, shows every tunnel.",
                    maxArguments: 1, completion: .tunnel),
        CommandSpec(name: "up", arguments: "<name>", summary: "Connect a tunnel",
                    details: "With --wait, exits 0 once a peer has completed a handshake, which shows the tunnel\n"
                        + "works, 2 if none has in the time allowed, and 1 if the tunnel fails to start.",
                    options: [OptionSpec(name: "--wait", value: .optional("seconds"),
                                         help: "Wait until a peer has completed a handshake (default 30 seconds)")],
                    minArguments: 1, maxArguments: 1, completion: .tunnel),
        CommandSpec(name: "down", arguments: "<name>", summary: "Disconnect a tunnel",
                    minArguments: 1, maxArguments: 1, completion: .tunnel),
        CommandSpec(name: "reconnect", arguments: "<name>",
                    summary: "Re-resolve endpoints and force a fresh handshake",
                    minArguments: 1, maxArguments: 1, completion: .tunnel),
        CommandSpec(name: "import", arguments: "<file.conf>", summary: "Import a wg-quick configuration",
                    details: "Use - as the file to read from standard input (requires --name).\n"
                        + "The tunnel is named after the file unless --name is given.",
                    options: [OptionSpec(name: "--name", value: .required("name"), help: "Name for the tunnel"),
                              OptionSpec(name: "--qr", help: "The file is an image showing the configuration as a QR code"),
                              OptionSpec(name: "--replace", help: "Replace an existing tunnel of the same name")],
                    minArguments: 1, maxArguments: 1, completion: .file),
        CommandSpec(name: "remove", aliases: ["rm"], arguments: "<name>", summary: "Delete a tunnel",
                    details: "Needs the tunnel's full name or identifier; a prefix is not enough.\n"
                        + "Asks for confirmation. When standard input is not a terminal, --yes is required.",
                    options: [OptionSpec(name: "--yes", short: "-y", help: "Do not ask for confirmation")],
                    minArguments: 1, maxArguments: 1, completion: .tunnel),
        CommandSpec(name: "diagnostics", arguments: "<name>",
                    summary: "Print diagnostics with the keys removed",
                    details: "The configuration with its keys removed, the routes and recent events.\n"
                        + "Addresses and hostnames it recognises are replaced with placeholders; read it before sharing it.",
                    minArguments: 1, maxArguments: 1, completion: .tunnel),
        CommandSpec(name: "genkey", summary: "Generate a private key",
                    details: "Works without the app running."),
        CommandSpec(name: "pubkey", summary: "Derive a public key from a private key on standard input",
                    details: "Works without the app running. Example: \(OxtunProduct.commandName) genkey | \(OxtunProduct.commandName) pubkey"),
        CommandSpec(name: "check", arguments: "<file.conf>", summary: "Validate a wg-quick configuration",
                    details: "Works without the app running. Use - to read standard input.\n"
                        + "Exits 1 if there are errors; warnings alone exit 0.",
                    minArguments: 1, maxArguments: 1, completion: .file),
        CommandSpec(name: "completions", arguments: "<zsh|bash|fish>",
                    summary: "Print a shell completion script",
                    minArguments: 1, maxArguments: 1, completion: .shell),
        CommandSpec(name: "help", arguments: "[command]", summary: "Show help", maxArguments: 1),
        // Tunnel names, one per line, for completion scripts. Never launches the app.
        CommandSpec(name: "__names", summary: "", hidden: true),
    ]

    static func find(_ name: String) -> CommandSpec? {
        commands.first { $0.name == name || $0.aliases.contains(name) }
    }
}

enum Command: Equatable, Sendable {
    case list
    case status(String?)
    case up(String, wait: TimeInterval?)
    case down(String)
    case reconnect(String)
    case importConfig(path: String, name: String?, replace: Bool, qr: Bool = false)
    case remove(String, yes: Bool)
    case diagnostics(String)
    case genkey
    case pubkey
    case check(String)
    case completions(String)
    case help(String?)
    case version
    case names
}

struct Invocation: Equatable, Sendable {
    var command: Command
    var json = false
    var noColor = false
}

struct UsageError: Error, Equatable {
    var message: String
    /// The command whose usage line should accompany the message.
    var command: String?
}

enum ArgumentParser {
    static let defaultWait: TimeInterval = 30

    static func parse(_ arguments: [String]) throws -> Invocation {
        // Global options take no values, so the first bare word is always the command.
        let commandIndex = arguments.firstIndex { !$0.hasPrefix("-") || $0 == "-" }
        if arguments.prefix(upTo: commandIndex ?? arguments.endIndex).contains("--") {
            throw UsageError(message: "missing command")
        }
        var spec: CommandSpec?
        if let commandIndex {
            guard let found = CommandTable.find(arguments[commandIndex]) else {
                throw UsageError(message: "unknown command '\(arguments[commandIndex])'")
            }
            spec = found
        }

        var values: [String: String?] = [:]
        var positionals: [String] = []
        var optionsEnded = false
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            defer { index += 1 }
            if index == commandIndex { continue }
            if optionsEnded || argument == "-" || !argument.hasPrefix("-") {
                positionals.append(argument)
                continue
            }
            if argument == "--" {
                optionsEnded = true
                continue
            }

            let (flag, inline) = split(argument)
            let known = CommandTable.globalOptions + (spec?.options ?? [])
            guard let option = known.first(where: { $0.name == flag || $0.short == flag }) else {
                throw UsageError(message: "unknown option '\(flag)'", command: spec?.name)
            }
            switch option.value {
            case .none:
                guard inline == nil else {
                    throw UsageError(message: "option '\(option.name)' takes no value", command: spec?.name)
                }
                values[option.name] = .some(nil)
            case .optional:
                values[option.name] = .some(inline)
            case .required(let placeholder):
                if let inline {
                    values[option.name] = inline
                } else if index + 1 < arguments.count {
                    index += 1
                    // `--name --replace` is a forgotten value, not a tunnel called "--replace".
                    guard !arguments[index].hasPrefix("-") else {
                        throw UsageError(message: "option '\(option.name)' needs a \(placeholder); to give one that starts "
                            + "with a dash, write \(option.name)=\(arguments[index])", command: spec?.name)
                    }
                    values[option.name] = arguments[index]
                } else {
                    throw UsageError(message: "option '\(option.name)' needs a \(placeholder)", command: spec?.name)
                }
            }
        }

        func has(_ name: String) -> Bool { values[name] != nil }
        var invocation = Invocation(command: .help(nil), json: has("--json"), noColor: has("--no-color"))

        if has("--help") {
            invocation.command = .help(spec?.name)
            return invocation
        }
        if has("--version") {
            invocation.command = .version
            return invocation
        }
        guard let spec else { throw UsageError(message: "missing command") }

        if positionals.count < spec.minArguments {
            throw UsageError(message: "'\(spec.name)' needs \(spec.arguments)", command: spec.name)
        }
        if positionals.count > spec.maxArguments {
            throw UsageError(message: "unexpected argument '\(positionals[spec.maxArguments])'", command: spec.name)
        }
        if let empty = positionals.first(where: \.isEmpty) {
            throw UsageError(message: "empty argument '\(empty)'", command: spec.name)
        }

        switch spec.name {
        case "list": invocation.command = .list
        case "status": invocation.command = .status(positionals.first)
        case "up":
            var wait: TimeInterval?
            if let value = values["--wait"] {
                wait = defaultWait
                if let value {
                    guard let seconds = TimeInterval(value), seconds.isFinite, seconds > 0 else {
                        throw UsageError(message: "invalid --wait value '\(value)': expected seconds", command: spec.name)
                    }
                    wait = seconds
                }
            }
            invocation.command = .up(positionals[0], wait: wait)
        case "down": invocation.command = .down(positionals[0])
        case "reconnect": invocation.command = .reconnect(positionals[0])
        case "import":
            let name = values["--name"] ?? nil
            if let name, name.trimmingCharacters(in: .whitespaces).isEmpty {
                throw UsageError(message: "--name must not be empty", command: spec.name)
            }
            if positionals[0] == "-" && name == nil {
                throw UsageError(message: "reading from standard input needs --name", command: spec.name)
            }
            invocation.command = .importConfig(path: positionals[0], name: name, replace: has("--replace"), qr: has("--qr"))
        case "remove": invocation.command = .remove(positionals[0], yes: has("--yes"))
        case "diagnostics": invocation.command = .diagnostics(positionals[0])
        case "genkey": invocation.command = .genkey
        case "pubkey": invocation.command = .pubkey
        case "check": invocation.command = .check(positionals[0])
        case "completions":
            guard ["zsh", "bash", "fish"].contains(positionals[0]) else {
                throw UsageError(message: "unsupported shell '\(positionals[0])'", command: spec.name)
            }
            invocation.command = .completions(positionals[0])
        case "help":
            if let topic = positionals.first {
                guard let found = CommandTable.find(topic) else {
                    throw UsageError(message: "unknown command '\(topic)'")
                }
                invocation.command = .help(found.name)
            }
        case "__names": invocation.command = .names
        default: throw UsageError(message: "unknown command '\(spec.name)'")
        }
        return invocation
    }

    private static func split(_ argument: String) -> (flag: String, inline: String?) {
        guard argument.hasPrefix("--"), let equals = argument.firstIndex(of: "=") else { return (argument, nil) }
        return (String(argument[..<equals]), String(argument[argument.index(after: equals)...]))
    }
}

enum Help {
    static func usageLine(_ spec: CommandSpec) -> String {
        var parts = ["\(OxtunProduct.commandName)", spec.name]
        if !spec.arguments.isEmpty { parts.append(spec.arguments) }
        parts += spec.options.map { "[\(synopsis($0))]" }
        return parts.joined(separator: " ")
    }

    static func text(for command: String?) -> String {
        guard let command, let spec = CommandTable.find(command) else { return overview }
        var lines = ["Usage: \(usageLine(spec))", "", spec.summary + "."]
        if !spec.details.isEmpty { lines += ["", spec.details] }
        if !spec.aliases.isEmpty { lines += ["", "Aliases: \(spec.aliases.joined(separator: ", "))"] }
        lines += ["", "Options:"] + optionLines(spec.options + CommandTable.globalOptions)
        return lines.joined(separator: "\n") + "\n"
    }

    private static var overview: String {
        let visible = CommandTable.commands.filter { !$0.hidden }
        let labels = visible.map { [$0.name, $0.arguments].filter { !$0.isEmpty }.joined(separator: " ") }
        let width = labels.map(\.count).max() ?? 0
        var lines = ["\(OxtunProduct.commandName) \(OxtunVersion.current) — control \(OxtunProduct.name) from the command line", "",
                     "Usage: \(OxtunProduct.commandName) <command> [options]", "", "Commands:"]
        for (label, spec) in zip(labels, visible) {
            lines.append("  " + label.padding(toLength: width + 2, withPad: " ", startingAt: 0) + spec.summary)
        }
        lines += ["", "Options:"] + optionLines(CommandTable.globalOptions)
        lines += ["", "A tunnel is given by name (case is ignored, and a prefix only one tunnel has",
                  "is enough, except for remove) or by its identifier, shown by status.",
                  "",
                  "With --json, list and status print an array of tunnels: id, name, state,",
                  "addresses, routes, onDemand, blocksOutsideTunnel (whether connections outside",
                  "the tunnel are blocked) and, while up, runtime (health, interfaceName,",
                  "startedAt, engineVersion, listenPort, resolvedEndpoints, peers with publicKey,",
                  "endpoint, lastHandshakeAgeSeconds, rxBytes, txBytes). Other commands print an",
                  "object with \"message\" or \"diagnostics\"; failures print \"error\". Keys are",
                  "always camelCase, and fields are only ever added.",
                  "Exit status: 0 success, 1 error, 2 timeout, 64 usage error.",
                  "Run '\(OxtunProduct.commandName) help <command>' for details."]
        return lines.joined(separator: "\n") + "\n"
    }

    private static func synopsis(_ option: OptionSpec) -> String {
        switch option.value {
        case .none: return option.name
        case .required(let placeholder): return "\(option.name) <\(placeholder)>"
        case .optional(let placeholder): return "\(option.name)[=<\(placeholder)>]"
        }
    }

    private static func optionLines(_ options: [OptionSpec]) -> [String] {
        let labels = options.map { ($0.short.map { "\($0), " } ?? "    ") + synopsis($0) }
        let width = labels.map(\.count).max() ?? 0
        return zip(labels, options).map {
            "  " + $0.padding(toLength: width + 2, withPad: " ", startingAt: 0) + $1.help
        }
    }
}
