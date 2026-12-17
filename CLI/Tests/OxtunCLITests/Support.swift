import Foundation
import OxtunKit
@testable import OxtunCLI
@testable import OxtunControl

/// Stands in for the app's tunnel store.
@MainActor
final class FakeStore: ControlHandling {
    var tunnels: [TunnelSummary] = []
    var requests: [ControlRequest] = []
    /// What a tunnel does after `up`.
    enum Start {
        /// A peer completes a handshake once `status` has been asked this many times.
        case answers(afterPolls: Int)
        /// Reports healthy, as an idle tunnel does, though no peer ever answers.
        case idle
        /// Stays "connecting" with no engine running.
        case neverStarts
        /// Comes up, then falls back to disconnected after this many polls.
        case drops(afterPolls: Int)
    }
    var start = Start.answers(afterPolls: 0)
    /// The reason the app gives once a dropped start is over.
    var failure: String?
    var delay: Duration?
    /// When set, every request but `list` is refused with this message.
    var refusal: String?
    /// Answers as the app does for an administrator's tunnel: peer statistics withheld.
    var withholdsStats = false

    /// Like the app, accepts a tunnel's identifier or its name.
    private func index(of reference: String) -> Int? {
        tunnels.firstIndex { $0.id.uuidString == reference || $0.name == reference }
    }

    func handle(_ request: ControlRequest) async -> ControlResponse {
        requests.append(request)
        if let delay { try? await Task.sleep(for: delay) }
        if let refusal, request != .list { return .failure(message: refusal) }
        switch request {
        case .list:
            return .tunnels(tunnels)
        case .status(let name):
            for index in tunnels.indices where tunnels[index].runtime?.stats.peers.first?.lastHandshakeAgeSecs == nil
                && tunnels[index].runtime != nil {
                switch start {
                case .answers(let polls) where polls > 0: start = .answers(afterPolls: polls - 1)
                case .drops(let polls) where polls > 0: start = .drops(afterPolls: polls - 1)
                case .answers:
                    tunnels[index].runtime?.health = .healthy
                    tunnels[index].runtime?.stats.peers[0].lastHandshakeAgeSecs = 0
                    tunnels[index].runtime?.stats.peers[0].hasSession = true
                    tunnels[index].hasCompletedHandshake = true
                case .idle:
                    tunnels[index].runtime?.health = .healthy
                case .drops:
                    tunnels[index].state = .disconnected
                    tunnels[index].runtime = nil
                    tunnels[index].lastError = failure
                case .neverStarts:
                    break
                }
            }
            let shown = tunnels.map { tunnel in
                var tunnel = tunnel
                if withholdsStats { tunnel.runtime?.stats = EngineStats() }
                return tunnel
            }
            guard let name else { return .tunnels(shown) }
            guard let index = index(of: name) else { return .failure(message: "no tunnel named \(name)") }
            return .tunnels([shown[index]])
        case .up(let name):
            guard let index = index(of: name) else { return .failure(message: "no tunnel named \(name)") }
            if case .neverStarts = start {
                tunnels[index].state = .connecting
            } else {
                let peer = EngineStats.Peer(publicKey: WGKey.generatePrivate().publicKey, endpoint: "203.0.113.7:51820",
                                            handshakePending: true)
                tunnels[index].state = .connected
                tunnels[index].runtime = TunnelRuntimeStatus(health: .handshaking, stats: EngineStats(peers: [peer]),
                                                             startedAt: Date(), engineVersion: "test")
            }
            return .ok(message: "Connecting \(tunnels[index].name)")
        case .down(let name):
            guard let index = index(of: name) else { return .failure(message: "no tunnel named \(name)") }
            tunnels[index].state = .disconnected
            tunnels[index].runtime = nil
            tunnels[index].hasCompletedHandshake = false
            return .ok(message: "Disconnected \(tunnels[index].name)")
        case .reconnect(let name):
            guard let index = index(of: name) else { return .failure(message: "no tunnel named \(name)") }
            return .ok(message: "Reconnecting \(tunnels[index].name)")
        case .importConfig(let name, _, let replace):
            if tunnels.contains(where: { $0.name == name }) {
                guard replace else { return .failure(message: "a tunnel named \(name) already exists") }
                return .ok(message: "Replaced \(name)")
            }
            tunnels.append(TunnelSummary(id: UUID(), name: name, state: .disconnected))
            return .ok(message: "Imported \(name)")
        case .remove(let name):
            guard let index = index(of: name) else { return .failure(message: "no tunnel named \(name)") }
            return .ok(message: "Removed \(tunnels.remove(at: index).name)")
        case .diagnostics(let name):
            guard let index = index(of: name) else { return .failure(message: "no tunnel named \(name)") }
            return .diagnostics("diagnostics for \(tunnels[index].name)\nPrivateKey = (redacted)")
        }
    }
}

/// A real server on a throwaway socket, backed by a FakeStore.
final class TestServer: Sendable {
    let directory: URL
    let socketPath: String
    let store: FakeStore
    let server: ControlSocketServer

    init(store: FakeStore, allowedUID: uid_t = geteuid(), ioTimeout: TimeInterval = 10, idleTimeout: TimeInterval = 2,
         maxConnections: Int = 32, directoryName: String? = nil, autostart: Bool = true) throws {
        // Short names: the socket path has to fit in sun_path.
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(directoryName ?? "oxt-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        socketPath = directory.appendingPathComponent("control.sock").path
        self.store = store
        server = ControlSocketServer(socketPath: socketPath, ioTimeout: ioTimeout, idleTimeout: idleTimeout,
                                     allowedUID: allowedUID, maxConnections: maxConnections) { request in
            await store.handle(request)
        }
        if autostart { try server.start() }
    }

    deinit {
        server.stop()
        try? FileManager.default.removeItem(at: directory)
    }

    /// Test servers run unsigned, so clients here vet them by user only.
    var client: ControlClient {
        ControlClient(socketPath: socketPath, connectTimeout: 2, responseTimeout: 10, peerCheck: ControlPeer.requireSameUser)
    }
}

/// Runs blocking work off the cooperative pool so the server's tasks are never starved.
func offload<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global().async { continuation.resume(with: Result { try work() }) }
    }
}

final class Capture: @unchecked Sendable {
    private let lock = NSLock()
    private var text = ""

    func append(_ chunk: String) { lock.withLock { text += chunk } }
    var value: String { lock.withLock { text } }
}

struct CLIResult: Sendable, Equatable {
    var code: Int32
    var out: String
    var err: String
}

struct CLIOptions: Sendable {
    var stdin = ""
    var stdinIsTTY = false
    var stdoutIsTTY = false
    var variables: [String: String] = [:]
    var mayLaunchApp = false
    var launchApp: @Sendable () -> Bool = { false }
    var launchTimeout: TimeInterval = 5
    var peerCheck: ControlClient.PeerCheck = ControlPeer.requireSameUser
    /// Records the byte limit of every read of standard input.
    var stdinLimits = Capture()
}

/// Drives the tool in-process against `socket` (nil: any use of the socket fails the command).
func oxtun(_ arguments: String..., socket: String?, options: CLIOptions = CLIOptions()) async -> CLIResult {
    let out = Capture()
    let err = Capture()
    let stdinLimits = options.stdinLimits
    var environment = CLIEnvironment(
        variables: options.variables,
        stdout: { out.append($0) },
        stderr: { err.append($0) },
        readStdin: { limit in
            stdinLimits.append("\(limit) ")
            return Data(options.stdin.utf8.prefix(limit))
        },
        readLine: { options.stdin.split(separator: "\n").first.map(String.init) },
        stdinIsTTY: options.stdinIsTTY,
        stdoutIsTTY: options.stdoutIsTTY,
        resolveSocket: {
            guard let socket else { throw CLIError(message: "socket must not be used") }
            return SocketTarget(path: socket, mayLaunchApp: options.mayLaunchApp)
        },
        peerCheck: options.peerCheck,
        launchApp: options.launchApp)
    environment.launchTimeout = options.launchTimeout
    environment.pollInterval = 0.05
    let ready = environment
    let code = (try? await offload { runCLI(arguments: arguments, environment: ready) }) ?? -1
    return CLIResult(code: code, out: out.value, err: err.value)
}

enum Fixtures {
    /// A valid config built from fresh keys and documentation addresses.
    static func config() -> String {
        """
        [Interface]
        PrivateKey = \(WGKey.generatePrivate().base64)
        Address = 192.0.2.2/24
        DNS = 192.0.2.1

        [Peer]
        PublicKey = \(WGKey.generatePrivate().publicKey.base64)
        Endpoint = vpn.example.com:51820
        AllowedIPs = 0.0.0.0/0
        PersistentKeepalive = 25

        """
    }

    static func write(_ text: String, named name: String = "office.txt") throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("oxt-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    static func tunnel(_ name: String, up: Bool = false) -> TunnelSummary {
        var tunnel = TunnelSummary(id: UUID(), name: name, state: up ? .connected : .disconnected,
                                   addresses: [IPCIDR("192.0.2.2/24")!], routes: [IPCIDR("0.0.0.0/0")!])
        if up {
            let peer = EngineStats.Peer(publicKey: WGKey.generatePrivate().publicKey, endpoint: "203.0.113.7:51820",
                                        lastHandshakeAgeSecs: 8, rxBytes: 44_879_052, txBytes: 2048)
            tunnel.runtime = TunnelRuntimeStatus(
                health: .healthy, interfaceName: "utun7", stats: EngineStats(listenPort: 51820, peers: [peer]),
                resolvedEndpoints: ["vpn.example.com:51820": "203.0.113.7:51820"],
                startedAt: Date(timeIntervalSinceNow: -7200), engineVersion: "test")
        }
        return tunnel
    }

    /// The `oxtun` executable SwiftPM built next to the test bundle.
    static var binary: URL? {
        // Bundle lookups do not see the test bundle under Swift Testing; ask dyld where this code lives.
        var info = Dl_info()
        guard dladdr(#dsohandle, &info) != 0, let name = info.dli_fname else { return nil }
        var url = URL(fileURLWithPath: String(cString: name))
        while url.pathExtension != "xctest" {
            guard url.path != "/" else { return nil }
            url.deleteLastPathComponent()
        }
        let tool = url.deletingLastPathComponent().appendingPathComponent("oxtun")
        return FileManager.default.isExecutableFile(atPath: tool.path) ? tool : nil
    }

    static func run(_ executable: URL, _ arguments: [String], stdin: String = "",
                    environment: [String: String] = [:]) async throws -> CLIResult {
        try await offload {
            let process = Process()
            process.executableURL = executable
            process.arguments = arguments
            process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
            let input = Pipe(), output = Pipe(), errors = Pipe()
            process.standardInput = input
            process.standardOutput = output
            process.standardError = errors
            try process.run()
            input.fileHandleForWriting.write(Data(stdin.utf8))
            input.fileHandleForWriting.closeFile()
            let out = output.fileHandleForReading.readDataToEndOfFile()
            let err = errors.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return CLIResult(code: process.terminationStatus, out: String(decoding: out, as: UTF8.self),
                             err: String(decoding: err, as: UTF8.self))
        }
    }
}

/// Bare sockets, for tests that play a misbehaving client or an impostor server.
enum RawSocket {
    private static func withAddress(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8)) }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
    }

    static func connect(_ path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard withAddress(path, { Darwin.connect(fd, $0, $1) }) == 0 else {
            let code = errno
            close(fd)
            throw ControlTransportError.io(operation: "connect", code: code)
        }
        return fd
    }

    /// Binds `path`; listens too unless `listening` is false (a dead socket file).
    static func bind(_ path: String, listening: Bool = true) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard withAddress(path, { Darwin.bind(fd, $0, $1) }) == 0, !listening || listen(fd, 4) == 0 else {
            let code = errno
            close(fd)
            throw ControlTransportError.io(operation: "bind", code: code)
        }
        return fd
    }

    /// Whether the peer closed `fd` within `milliseconds` without sending anything.
    static func closedSilently(_ fd: Int32, within milliseconds: Int32) -> Bool {
        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&descriptor, 1, milliseconds) > 0 else { return false }
        var byte: UInt8 = 0
        return read(fd, &byte, 1) == 0
    }
}
