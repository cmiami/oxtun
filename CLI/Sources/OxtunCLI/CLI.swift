// Entry point and command implementations. Everything the tool touches goes
// through CLIEnvironment so tests can drive it in-process.

import Foundation
import OxtunControl
import OxtunKit
import OxtunQR

public enum ExitCode {
    public static let ok: Int32 = 0
    public static let failure: Int32 = 1
    public static let timeout: Int32 = 2
    public static let usage: Int32 = 64
}

public struct SocketTarget: Sendable {
    public var path: String
    /// False when the path was forced (tests): there is no app to launch behind it.
    public var mayLaunchApp: Bool

    public init(path: String, mayLaunchApp: Bool) {
        self.path = path
        self.mayLaunchApp = mayLaunchApp
    }
}

public struct CLIEnvironment: Sendable {
    public var variables: [String: String]
    public var stdout: @Sendable (String) -> Void
    public var stderr: @Sendable (String) -> Void
    /// Reads standard input to its end, but never more than the given number of bytes.
    public var readStdin: @Sendable (_ limit: Int) throws -> Data
    public var readLine: @Sendable () -> String?
    public var stdinIsTTY: Bool
    public var stdoutIsTTY: Bool
    public var resolveSocket: @Sendable () throws -> SocketTarget
    /// Vets whoever answers on the socket before anything is sent to it.
    public var peerCheck: ControlClient.PeerCheck
    /// Starts the app in the background; false if that could not even be attempted.
    public var launchApp: @Sendable () -> Bool
    public var launchTimeout: TimeInterval = 5
    public var pollInterval: TimeInterval = 0.5
    public var sleep: @Sendable (TimeInterval) -> Void
    /// Monotonic seconds.
    public var now: @Sendable () -> TimeInterval

    public init(variables: [String: String],
                stdout: @escaping @Sendable (String) -> Void,
                stderr: @escaping @Sendable (String) -> Void,
                readStdin: @escaping @Sendable (_ limit: Int) throws -> Data,
                readLine: @escaping @Sendable () -> String?,
                stdinIsTTY: Bool,
                stdoutIsTTY: Bool,
                resolveSocket: @escaping @Sendable () throws -> SocketTarget,
                peerCheck: @escaping ControlClient.PeerCheck,
                launchApp: @escaping @Sendable () -> Bool,
                sleep: @escaping @Sendable (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
                now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.variables = variables
        self.stdout = stdout
        self.stderr = stderr
        self.readStdin = readStdin
        self.readLine = readLine
        self.stdinIsTTY = stdinIsTTY
        self.stdoutIsTTY = stdoutIsTTY
        self.resolveSocket = resolveSocket
        self.peerCheck = peerCheck
        self.launchApp = launchApp
        self.sleep = sleep
        self.now = now
    }

    public static func live() -> CLIEnvironment {
        let variables = ProcessInfo.processInfo.environment
        var target = SocketTarget(path: ControlSocketLocation.defaultSocketPath, mayLaunchApp: true)
        var peerCheck: ControlClient.PeerCheck = ControlPeer.requireApp
        #if DEBUG
        // Lets the package's tests aim the tool they just built at their own
        // server. Not compiled into release builds.
        if let path = variables["OXTUN_CONTROL_SOCKET"], !path.isEmpty {
            target = SocketTarget(path: path, mayLaunchApp: false)
            peerCheck = ControlPeer.requireSameUser
        }
        #endif
        return CLIEnvironment(
            variables: variables,
            stdout: { writeAll(STDOUT_FILENO, $0) },
            stderr: { writeAll(STDERR_FILENO, $0) },
            readStdin: { try BoundedInput.read(FileHandle.standardInput, limit: $0) },
            readLine: { Swift.readLine() },
            stdinIsTTY: isatty(STDIN_FILENO) != 0,
            stdoutIsTTY: isatty(STDOUT_FILENO) != 0,
            resolveSocket: { [target] in target },
            peerCheck: peerCheck,
            launchApp: { AppLauncher.launchInBackground(toolAt: Bundle.main.executableURL) })
    }
}

enum BoundedInput {
    /// Everything up to end of file, or the first `limit` bytes, whichever is
    /// less, so an endless or enormous input cannot exhaust memory. A failed read
    /// (a directory, an I/O error) throws rather than passing for the end of the file.
    static func read(_ handle: FileHandle, limit: Int) throws -> Data {
        var data = Data()
        while data.count < limit, let chunk = try handle.read(upToCount: min(64 * 1024, limit - data.count)), !chunk.isEmpty {
            data.append(chunk)
        }
        return data
    }
}

enum AppLauncher {
    /// The Oxtun app that contains the tool at `tool`, if it sits in one
    /// (Oxtun.app/Contents/Helpers/oxtun). Links are followed first, so a
    /// /usr/local/bin/oxtun link leads back to the app.
    static func enclosingApp(ofToolAt tool: URL) -> URL? {
        var url = tool.resolvingSymlinksInPath()
        while url.path != "/" && !url.path.isEmpty {
            url.deleteLastPathComponent()
            if url.pathExtension == "app" {
                return Bundle(url: url)?.bundleIdentifier == OxtunIdentifiers.appBundleID ? url : nil
            }
        }
        return nil
    }

    /// Opens the app this tool shipped in. A lookup by identifier could start a
    /// different copy, so it is only used when the tool was moved out of its app.
    static func openArguments(toolAt tool: URL?) -> [String] {
        // -g: do not bring the app to the front.
        if let tool, let app = enclosingApp(ofToolAt: tool) { return ["-g", app.path] }
        return ["-g", "-b", OxtunIdentifiers.appBundleID]
    }

    static func launchInBackground(toolAt tool: URL?) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = openArguments(toolAt: tool)
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }
}

/// Plain write(2): FileHandle raises an Objective-C exception when the reader has gone away.
private func writeAll(_ fd: Int32, _ text: String) {
    var bytes = Array(text.utf8)[...]
    while !bytes.isEmpty {
        let count = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        if count < 0 {
            if errno == EINTR { continue }
            // `oxtun list | head -1`: nobody is reading any more, so stop quietly.
            if errno == EPIPE && fd == STDOUT_FILENO { exit(ExitCode.ok) }
            return
        }
        bytes = bytes.dropFirst(count)
    }
}

/// Runs one invocation and returns the process exit status.
public func runCLI(arguments: [String], environment: CLIEnvironment) -> Int32 {
    // Writing to a closed pipe (`oxtun list | head -1`) should end quietly.
    signal(SIGPIPE, SIG_IGN)

    let invocation: Invocation
    do {
        invocation = try ArgumentParser.parse(arguments)
    } catch let error as UsageError {
        // The message quotes what was typed, which may have been pasted from anywhere.
        environment.stderr("\(OxtunProduct.commandName): \(Terminal.printable(error.message))\n")
        if let command = error.command, let spec = CommandTable.find(command) {
            environment.stderr("Usage: \(Help.usageLine(spec))\n")
        }
        environment.stderr("Run '\(OxtunProduct.commandName) help' for a list of commands.\n")
        return ExitCode.usage
    } catch {
        environment.stderr("\(OxtunProduct.commandName): \(Terminal.printable(error.localizedDescription))\n")
        return ExitCode.usage
    }

    let runner = Runner(environment: environment, invocation: invocation)
    do {
        return try runner.run()
    } catch let error as CLIError {
        runner.report(error.message)
        return error.exitCode
    } catch {
        runner.report(error.localizedDescription)
        return ExitCode.failure
    }
}

struct CLIError: Error {
    var message: String
    var exitCode: Int32 = ExitCode.failure
}

struct Runner {
    let environment: CLIEnvironment
    let invocation: Invocation

    /// Largest configuration accepted; leaves room for the JSON envelope and string escaping.
    static let maxConfigBytes = ControlLimits.maxMessageBytes / 4

    private var json: Bool { invocation.json }

    private var style: Style {
        let disabled = invocation.noColor || json || !environment.stdoutIsTTY
            || !(environment.variables["NO_COLOR"] ?? "").isEmpty
            || environment.variables["TERM"] == "dumb"
        return Style(enabled: !disabled)
    }

    func run() throws -> Int32 {
        switch invocation.command {
        case .help(let topic):
            environment.stdout(Help.text(for: topic))
        case .version:
            environment.stdout("\(OxtunProduct.commandName) \(OxtunVersion.current)\n")
        case .completions(let shell):
            environment.stdout(Completions.script(for: shell))
        case .genkey:
            let key = WGKey.generatePrivate().base64
            json ? try emit(KeyOutput(privateKey: key)) : environment.stdout(key + "\n")
        case .pubkey:
            try pubkey()
        case .check(let path):
            return try check(path)
        case .list:
            let tunnels = try expectTunnels(send(.list))
            json ? try emit(tunnels.map(TunnelOutput.init)) : environment.stdout(Render.table(tunnels, style: style))
        case .status(let query):
            try status(query)
        case .up(let query, let wait):
            try up(query, wait: wait)
        case .down(let query):
            try acknowledge(send(.down(tunnel: resolve(query).id.uuidString)))
        case .reconnect(let query):
            try acknowledge(send(.reconnect(tunnel: resolve(query).id.uuidString)))
        case .importConfig(let path, let name, let replace, let qr):
            try importConfig(path: path, name: name, replace: replace, qr: qr)
        case .remove(let query, let yes):
            try remove(query, yes: yes)
        case .diagnostics(let query):
            guard case .diagnostics(let bundle) = try checked(send(.diagnostics(tunnel: resolve(query).id.uuidString))) else {
                throw Self.unexpectedReply
            }
            if json {
                try emit(DiagnosticsOutput(diagnostics: bundle))
            } else {
                let text = Terminal.printable(bundle, multiline: true)
                environment.stdout(text.hasSuffix("\n") ? text : text + "\n")
            }
        case .names:
            // Completion must stay quick and silent, so no launch and no error text.
            // Only valid names are offered: one line each, nothing a shell could act on.
            guard let target = try? environment.resolveSocket(),
                  case .tunnels(let tunnels)? = try? ControlClient(socketPath: target.path, connectTimeout: 1, responseTimeout: 2,
                                                                   peerCheck: environment.peerCheck).send(.list) else {
                return ExitCode.failure
            }
            environment.stdout(tunnels.map(\.name).filter(TunnelConfig.isValidName).map { $0 + "\n" }.joined())
        }
        return ExitCode.ok
    }

    func report(_ message: String) {
        if json, let data = try? WireCodec.encode(ErrorOutput(error: message)) {
            environment.stdout(Terminal.escapingHazards(inJSON: String(decoding: data, as: UTF8.self)) + "\n")
        } else {
            // Later lines of a message from elsewhere are indented, so none can pass for a line of our own.
            let lines = Terminal.printable(message, multiline: true).split(separator: "\n", omittingEmptySubsequences: false)
            environment.stderr("\(OxtunProduct.commandName): \(lines.joined(separator: "\n  "))\n")
        }
    }

    private func emit<T: Encodable>(_ value: T) throws {
        let text = String(decoding: try WireCodec.encode(value), as: UTF8.self)
        environment.stdout(Terminal.escapingHazards(inJSON: text) + "\n")
    }

    /// Prints a message that came from the app as exactly one line.
    private func say(_ external: String) {
        environment.stdout(Terminal.printable(external) + "\n")
    }

    // MARK: Talking to the app

    private func send(_ request: ControlRequest) throws -> ControlResponse {
        let target = try environment.resolveSocket()
        let client = ControlClient(socketPath: target.path, peerCheck: environment.peerCheck)
        do {
            do {
                return try client.send(request)
            } catch let error as ControlTransportError
                where error.isUnavailable && target.mayLaunchApp && environment.launchApp() {
                // The app was started; give it a moment to begin listening.
                let deadline = environment.now() + environment.launchTimeout
                while true {
                    environment.sleep(0.25)
                    do {
                        return try client.send(request)
                    } catch let error as ControlTransportError where error.isUnavailable && environment.now() < deadline {
                        continue
                    }
                }
            }
        } catch let error as ControlTransportError {
            throw Self.explain(error)
        }
    }

    /// What went wrong in plain words, then what to do about it.
    private static func explain(_ error: ControlTransportError) -> CLIError {
        switch error {
        case .socketUnavailable:
            return CLIError(message: "\(OxtunProduct.name) isn't running. Open the app and try again.")
        case .timedOut:
            return CLIError(message: "\(OxtunProduct.name) didn't answer in time. Try again; if it keeps happening, quit \(OxtunProduct.name) and open it again.",
                            exitCode: ExitCode.timeout)
        case .messageTooLarge:
            return CLIError(message: "That is too much to send to \(OxtunProduct.name) at once. Use a smaller file.")
        case .malformedResponse:
            return unexpectedReply
        case .untrustedPeer:
            return CLIError(message: "\(OxtunProduct.commandName) couldn't confirm it was talking to the \(OxtunProduct.name) app, so it sent nothing. "
                + "Quit \(OxtunProduct.name), open it again from your Applications folder, then retry.")
        default:
            return CLIError(message: "Couldn't reach \(OxtunProduct.name). Quit the app, open it again, then retry.")
        }
    }

    private static let unexpectedReply =
        CLIError(message: "\(OxtunProduct.name) sent a reply this tool doesn't understand. Update \(OxtunProduct.name) and \(OxtunProduct.commandName) so their versions match.")

    private func checked(_ response: ControlResponse) throws -> ControlResponse {
        if case .failure(let message) = response { throw CLIError(message: message) }
        return response
    }

    private func expectTunnels(_ response: ControlResponse) throws -> [TunnelSummary] {
        guard case .tunnels(let tunnels) = try checked(response) else { throw Self.unexpectedReply }
        return tunnels
    }

    private func acknowledge(_ response: ControlResponse) throws {
        guard case .ok(let message) = try checked(response) else { throw Self.unexpectedReply }
        json ? try emit(MessageOutput(message: message)) : say(message)
    }

    /// The tunnel the user means. The app is then addressed by the tunnel's
    /// identifier, so a rename in between cannot redirect the request.
    private func resolve(_ query: String, exactOnly: Bool = false) throws -> TunnelSummary {
        try TunnelNames.resolve(query, among: expectTunnels(send(.list)), exactOnly: exactOnly)
    }

    // MARK: Commands

    private func status(_ query: String?) throws {
        var tunnels: [TunnelSummary]
        if let query {
            let tunnel = try resolve(query)
            tunnels = try expectTunnels(send(.status(tunnel: tunnel.id.uuidString))).filter { $0.id == tunnel.id }
        } else {
            tunnels = try expectTunnels(send(.status(tunnel: nil)))
        }
        json ? try emit(tunnels.map(TunnelOutput.init)) : environment.stdout(Render.details(tunnels, style: style))
    }

    private func up(_ query: String, wait: TimeInterval?) throws {
        let tunnel = try resolve(query)
        let reference = tunnel.id.uuidString
        guard case .ok(let message) = try checked(send(.up(tunnel: reference))) else { throw Self.unexpectedReply }
        guard let wait else {
            json ? try emit(MessageOutput(message: message)) : say(message)
            return
        }
        if !json { say(message) }

        let name = Terminal.printable(tunnel.name)
        let deadline = environment.now() + wait
        var started = false
        while true {
            let current = try expectTunnels(send(.status(tunnel: reference))).first { $0.id == tunnel.id }
            // Proof that the tunnel works: a peer has completed a handshake since this start.
            // "Healthy" is not that; an idle tunnel is healthy before anyone has answered.
            // The app sets this for managed tunnels too, whose peer statistics it withholds.
            if current?.hasCompletedHandshake == true {
                let done = "\(name) is up: a peer completed a handshake"
                json ? try emit(MessageOutput(message: done)) : say(done)
                return
            }

            let state = current?.state ?? .invalid
            if state != .disconnected { started = true }
            let stopped = state == .invalid || (started && state == .disconnected) || current?.runtime?.stats.tunClosed == true
            if stopped {
                // The app learns the extension's reason a moment after the state changes; ask once more for it.
                var reason = current?.lastError
                if reason == nil {
                    environment.sleep(environment.pollInterval)
                    reason = try? expectTunnels(send(.status(tunnel: reference))).first { $0.id == tunnel.id }?.lastError
                }
                throw CLIError(message: reason.map { "\(name) failed to start: \(Terminal.printable($0))" }
                    ?? "\(name) failed to start. Open \(OxtunProduct.name) to see why.")
            }
            if environment.now() >= deadline {
                throw CLIError(message: Self.noAnswer(name: name, runtime: current?.runtime, lastError: current?.lastError, after: wait),
                               exitCode: ExitCode.timeout)
            }
            environment.sleep(min(environment.pollInterval, max(0.05, deadline - environment.now())))
        }
    }

    /// Why the wait ran out: the tunnel never came up, or it is up and nobody answered.
    static func noAnswer(name: String, runtime: TunnelRuntimeStatus?, lastError: String? = nil, after wait: TimeInterval) -> String {
        let waited = Render.seconds(wait)
        guard let runtime else {
            if let lastError { return "\(name) did not start within \(waited): \(Terminal.printable(lastError))" }
            return "\(name) did not start within \(waited). Open \(OxtunProduct.name) to see why."
        }
        if runtime.health == .waitingForNetwork {
            return "\(name) is up, but has been waiting for a network connection for \(waited). Check that this Mac is online."
        }
        // A managed tunnel's summary lists no peers at all; nothing can be said about them then.
        if !runtime.stats.peers.isEmpty, !runtime.stats.peers.contains(where: { $0.endpoint != nil }) {
            return "\(name) is up, but no peer answered within \(waited). None of its peers has an Endpoint, "
                + "so it can only wait for one of them to connect."
        }
        return "\(name) is up, but no peer answered within \(waited). "
            + "Check the peer's Endpoint and keys, and that the server is reachable."
    }

    /// A configuration from a file or standard input, read without ever holding
    /// more than one byte past the size limit.
    private func readConfig(_ path: String) throws -> String {
        let data = try readData(path, limit: Self.maxConfigBytes)
        guard let text = String(data: data, encoding: .utf8) else {
            throw CLIError(message: "\(source(path)) is not UTF-8 text")
        }
        return text
    }

    /// The one configuration in an image of a QR code.
    private func readCode(_ path: String) throws -> String {
        let found = QRConfigurations.read(try readData(path, limit: QRConfigurations.maximumImageBytes))
        guard let text = found.first else {
            throw CLIError(message: "\(source(path)) does not show a WireGuard QR code")
        }
        guard found.count == 1 else {
            throw CLIError(message: "\(source(path)) shows more than one WireGuard QR code")
        }
        return text
    }

    private func source(_ path: String) -> String { path == "-" ? "standard input" : path }

    private func readData(_ path: String, limit: Int) throws -> Data {
        let data: Data
        do {
            if path == "-" {
                data = try environment.readStdin(limit + 1)
            } else {
                let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
                defer { try? handle.close() }
                data = try BoundedInput.read(handle, limit: limit + 1)
            }
        } catch {
            throw CLIError(message: "cannot read \(source(path)): \(error.localizedDescription)")
        }
        guard data.count <= limit else {
            throw CLIError(message: "\(source(path)) is too large to be a WireGuard configuration")
        }
        return data
    }

    private func label(_ path: String) -> String { path == "-" ? "<stdin>" : path }

    private func defaultName(for path: String) -> String {
        path == "-" ? "stdin" : URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
    }

    /// The kit's verdict on a name and configuration: the same check the app
    /// makes, so anything it would refuse is reported here first, with line numbers.
    private func inspect(_ text: String, name: String) -> [CheckOutput.Issue] {
        TunnelConfig.importCheck(wgQuick: text, name: name).issues.map {
            CheckOutput.Issue(id: $0.id, severity: $0.severity == .error ? "error" : "warning", line: $0.line, message: $0.message)
        }
    }

    private func line(for issue: CheckOutput.Issue, in path: String, style: Style) -> String {
        let tag = issue.severity == "error" ? style.red("error") : style.yellow("warning")
        return "\(Render.location(label(path), line: issue.line))\(tag): \(Terminal.printable(issue.message))\n"
    }

    private func importConfig(path: String, name: String?, replace: Bool, qr: Bool) throws {
        let text = try qr ? readCode(path) : readConfig(path)
        let name = name ?? defaultName(for: path)
        let issues = inspect(text, name: name)
        let errors = issues.filter { $0.severity == "error" }.count
        // Findings go to standard error so --json output stays one document.
        let plain = Style(enabled: false)
        for issue in issues { environment.stderr(line(for: issue, in: path, style: plain)) }
        guard errors == 0 else {
            throw CLIError(message: "\(label(path)) was not imported: fix the \(Render.count(errors, "error")) above first")
        }
        try acknowledge(send(.importConfig(name: name, wgQuick: text, replace: replace)))
    }

    private func remove(_ query: String, yes: Bool) throws {
        if !yes && !environment.stdinIsTTY {
            throw CLIError(message: "refusing to remove without confirmation: pass --yes when not running in a terminal",
                           exitCode: ExitCode.usage)
        }
        // Deleting on a guess is how the wrong tunnel gets deleted: full name or identifier only.
        let tunnel = try resolve(query, exactOnly: true)
        if !yes {
            environment.stderr("Remove tunnel '\(Terminal.printable(tunnel.name))'? This cannot be undone. [y/N] ")
            let answer = environment.readLine()?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
            guard answer == "y" || answer == "yes" else {
                throw CLIError(message: "not removed")
            }
        }
        try acknowledge(send(.remove(tunnel: tunnel.id.uuidString)))
    }

    private func pubkey() throws {
        // A key is 44 characters; anything much longer is not one.
        let input = String(decoding: try environment.readStdin(1024), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // Foundation ignores stray bits in the last character; wg(8) refuses such a key, and so does the parser.
        guard let key = WGKey(base64: input), key.base64 == input else {
            throw CLIError(message: "standard input is not a WireGuard key (expected 32 bytes of base64)")
        }
        let publicKey = key.publicKey.base64
        json ? try emit(KeyOutput(publicKey: publicKey)) : environment.stdout(publicKey + "\n")
    }

    private func check(_ path: String) throws -> Int32 {
        // Only the configuration is being judged here, so the file's name must not fail it.
        let issues = inspect(try readConfig(path), name: TunnelConfig.sanitizedName(defaultName(for: path)))
        let errors = issues.filter { $0.severity == "error" }.count

        if json {
            try emit(CheckOutput(valid: errors == 0, issues: issues))
        } else {
            let style = self.style
            let file = Terminal.printable(label(path))
            for issue in issues { environment.stdout(line(for: issue, in: path, style: style)) }
            let warnings = issues.count - errors
            if errors > 0 {
                environment.stdout("\(file): \(Render.count(errors, "error")), \(Render.count(warnings, "warning"))\n")
            } else if warnings > 0 {
                environment.stdout("\(file): OK, \(Render.count(warnings, "warning"))\n")
            } else {
                environment.stdout("\(file): OK\n")
            }
        }
        return errors == 0 ? ExitCode.ok : ExitCode.failure
    }
}

enum TunnelNames {
    /// Finds the tunnel a user means: by identifier, by name, by name ignoring
    /// case, and, unless `exactOnly`, by a prefix only one tunnel has.
    static func resolve(_ query: String, among tunnels: [TunnelSummary], exactOnly: Bool) throws -> TunnelSummary {
        if let id = UUID(uuidString: query), let tunnel = tunnels.first(where: { $0.id == id }) { return tunnel }
        if let tunnel = tunnels.first(where: { $0.name == query }) { return tunnel }

        // Names and the query are quoted in messages, each kept to one line.
        func listed(_ tunnels: [TunnelSummary]) -> String {
            tunnels.map { Terminal.printable($0.name) }.sorted().joined(separator: ", ")
        }
        let quoted = Terminal.printable(query)
        let folded = query.lowercased()
        let sameName = tunnels.filter { $0.name.lowercased() == folded }
        if sameName.count == 1 { return sameName[0] }
        if sameName.count > 1 {
            throw CLIError(message: "'\(quoted)' is ambiguous: \(listed(sameName))")
        }

        let prefixed = tunnels.filter { $0.name.lowercased().hasPrefix(folded) }
        if exactOnly {
            let hint = prefixed.isEmpty ? "" : " Did you mean \(listed(prefixed))?"
            throw CLIError(message: "no tunnel is named '\(quoted)'. This command needs the full name or the tunnel's identifier.\(hint)")
        }
        switch prefixed.count {
        case 1:
            return prefixed[0]
        case 0:
            let known = tunnels.isEmpty ? "There are no tunnels." : "Tunnels: \(listed(tunnels))."
            throw CLIError(message: "no tunnel matches '\(quoted)'. \(known)")
        default:
            throw CLIError(message: "'\(quoted)' is ambiguous: \(listed(prefixed))")
        }
    }
}
