// ControlTransport.swift — the CLI <-> app control channel.
//
// Shared by the app (server side, owned by App/AppModel.swift)
// and the `oxtun` tool (client side).
//
// Protocol: Unix domain stream socket, one request per connection. The client
// writes one line of JSON (a ControlRequest), the server answers with one line
// of JSON (a ControlResponse) and closes.

import Foundation
import OxtunKit

// MARK: - Errors and limits

public enum ControlLimits {
    /// Largest request line, excluding the newline.
    public static let maxMessageBytes = 1 << 20
    /// Largest response line. Larger than a request: a list of tunnels carries every tunnel's routes,
    /// and the CLI needs that list to find a tunnel by name.
    public static let maxResponseBytes = 32 << 20
    /// `sockaddr_un.sun_path` capacity on Darwin, including the trailing NUL.
    public static let socketPathCapacity = 104
}

public enum ControlTransportError: Error, LocalizedError, Equatable {
    /// Nothing is listening: the socket file is missing or refuses connections.
    case socketUnavailable(path: String, code: Int32)
    case pathTooLong(String)
    case insecureDirectory(String)
    /// Another live server already owns the socket.
    case alreadyRunning(String)
    case timedOut(String)
    case connectionClosed
    case messageTooLarge
    case io(operation: String, code: Int32)
    case malformedResponse(String)
    /// The process on the other end is not one this side is willing to talk to.
    case untrustedPeer

    public var errorDescription: String? {
        switch self {
        case .socketUnavailable(let path, let code):
            return "nothing is listening on \(path) (\(String(cString: strerror(code))))"
        case .pathTooLong(let path):
            return "socket path is longer than the \(ControlLimits.socketPathCapacity - 1) bytes a Unix socket allows: \(path)"
        case .insecureDirectory(let path):
            return "\(path) is not a private directory (mode 0700) owned by the current user"
        case .alreadyRunning(let path):
            return "another process is already serving \(path)"
        case .timedOut(let what):
            return "timed out while \(what)"
        case .connectionClosed:
            return "the connection was closed before a complete message arrived"
        case .messageTooLarge:
            return "message exceeds \(ControlLimits.maxMessageBytes) bytes"
        case .io(let operation, let code):
            return "\(operation) failed: \(String(cString: strerror(code)))"
        case .malformedResponse(let detail):
            return "malformed response: \(detail)"
        case .untrustedPeer:
            return "the process on the other end of the socket could not be verified"
        }
    }

    /// True when the app is simply not running (as opposed to misbehaving).
    public var isUnavailable: Bool {
        if case .socketUnavailable = self { return true }
        return false
    }
}

// MARK: - Socket location

public enum ControlSocketLocation {
    /// The server's own directory inside the app's Application Support folder. Frameworks create
    /// that folder too, with ordinary permissions; this one only the server makes, closed to others.
    public static let directoryName = "control"

    /// `~/Library/Application Support/<app bundle id>/control/control.sock`. The app and
    /// the tool both derive it from the same constants, so neither has to find the other.
    public static var defaultSocketPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
            .appendingPathComponent(OxtunIdentifiers.appBundleID, isDirectory: true)
            .appendingPathComponent(directoryName, isDirectory: true)
            .appendingPathComponent(OxtunIdentifiers.controlSocketName)
            .path
    }
}

// MARK: - Socket plumbing

private struct Deadline {
    let end: UInt64

    init(seconds: TimeInterval) {
        end = DispatchTime.now().uptimeNanoseconds &+ UInt64(max(0, seconds) * 1_000_000_000)
    }

    var remainingMilliseconds: Int32 {
        let now = DispatchTime.now().uptimeNanoseconds
        return now >= end ? 0 : Int32(min((end - now) / 1_000_000 + 1, UInt64(Int32.max)))
    }
}

private enum SocketIO {
    static func makeSocket() throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ControlTransportError.io(operation: "socket", code: errno) }
        configure(fd)
        return fd
    }

    static func configure(_ fd: Int32) {
        // A peer that hangs up early must produce EPIPE, not kill the process.
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    }

    static func withAddress<T>(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) throws -> T {
        var address = sockaddr_un()
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            throw ControlTransportError.pathTooLong(path)
        }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    static func wait(_ fd: Int32, for events: Int32, until deadline: Deadline, doing what: String) throws {
        while true {
            var descriptor = pollfd(fd: fd, events: Int16(events), revents: 0)
            let remaining = deadline.remainingMilliseconds
            guard remaining > 0 else { throw ControlTransportError.timedOut(what) }
            let result = poll(&descriptor, 1, remaining)
            if result > 0 { return }
            if result == 0 { throw ControlTransportError.timedOut(what) }
            if errno != EINTR { throw ControlTransportError.io(operation: "poll", code: errno) }
        }
    }

    static func connect(to path: String, timeout: TimeInterval) throws -> Int32 {
        let fd = try makeSocket()
        do {
            let result = try withAddress(path) { Darwin.connect(fd, $0, $1) }
            if result != 0 {
                var code = errno
                if code == EINPROGRESS {
                    try wait(fd, for: POLLOUT, until: Deadline(seconds: timeout), doing: "connecting")
                    var length = socklen_t(MemoryLayout<Int32>.size)
                    code = 0
                    getsockopt(fd, SOL_SOCKET, SO_ERROR, &code, &length)
                }
                switch code {
                case 0: break
                case ENOENT, ECONNREFUSED, ENOTDIR:
                    throw ControlTransportError.socketUnavailable(path: path, code: code)
                default:
                    throw ControlTransportError.io(operation: "connect", code: code)
                }
            }
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    /// Reads up to and excluding the first newline. A line cut short by EOF is
    /// still returned, so a peer that forgets the newline is tolerated.
    static func readLine(_ fd: Int32, limit: Int, until deadline: Deadline, doing what: String) throws -> Data {
        var line = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            try wait(fd, for: POLLIN, until: deadline, doing: what)
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                throw ControlTransportError.io(operation: "read", code: errno)
            }
            if count == 0 {
                if line.isEmpty { throw ControlTransportError.connectionClosed }
                return line
            }
            if let newline = buffer[..<count].firstIndex(of: 0x0A) {
                line.append(contentsOf: buffer[..<newline])
                guard line.count <= limit else { throw ControlTransportError.messageTooLarge }
                return line
            }
            line.append(contentsOf: buffer[..<count])
            guard line.count <= limit else { throw ControlTransportError.messageTooLarge }
        }
    }

    static func writeAll(_ fd: Int32, _ data: Data, until deadline: Deadline, doing what: String) throws {
        var offset = 0
        while offset < data.count {
            try wait(fd, for: POLLOUT, until: deadline, doing: what)
            let count = data.withUnsafeBytes { write(fd, $0.baseAddress! + offset, $0.count - offset) }
            if count < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                throw ControlTransportError.io(operation: "write", code: errno)
            }
            offset += count
        }
    }

    /// One JSON document on one line. JSON strings cannot contain raw line
    /// breaks, so any present are formatting and safe to drop.
    static func frame<T: Encodable>(_ value: T) throws -> Data {
        var data = try WireCodec.encode(value)
        data.removeAll { $0 == 0x0A || $0 == 0x0D }
        data.append(0x0A)
        return data
    }
}

// MARK: - Client

public struct ControlClient: Sendable {
    /// Decides whether the process that accepted the connection may be sent a
    /// request. Throws to refuse. See `ControlPeer`.
    public typealias PeerCheck = @Sendable (_ socket: Int32) throws -> Void

    public var socketPath: String
    public var connectTimeout: TimeInterval
    /// Generous by default: bringing a tunnel up can wait on a system prompt.
    public var responseTimeout: TimeInterval
    public var peerCheck: PeerCheck

    public init(socketPath: String, connectTimeout: TimeInterval = 3, responseTimeout: TimeInterval = 120,
                peerCheck: @escaping PeerCheck) {
        self.socketPath = socketPath
        self.connectTimeout = connectTimeout
        self.responseTimeout = responseTimeout
        self.peerCheck = peerCheck
    }

    /// Blocking round trip. Throws `ControlTransportError`.
    public func send(_ request: ControlRequest) throws -> ControlResponse {
        let frame = try SocketIO.frame(request)
        guard frame.count - 1 <= ControlLimits.maxMessageBytes else { throw ControlTransportError.messageTooLarge }
        let reply = try exchange(frame)
        do {
            return try WireCodec.decode(ControlResponse.self, from: reply)
        } catch {
            throw ControlTransportError.malformedResponse(String(describing: error))
        }
    }

    /// Sends `payload` verbatim and returns the reply line.
    func exchange(_ payload: Data) throws -> Data {
        let fd = try SocketIO.connect(to: socketPath, timeout: connectTimeout)
        defer { close(fd) }
        // Requests can carry private keys, so nothing is written until the listener is vetted.
        try peerCheck(fd)
        do {
            try SocketIO.writeAll(fd, payload, until: Deadline(seconds: connectTimeout + 10), doing: "sending the request")
        } catch ControlTransportError.io(operation: "write", code: EPIPE) {
            // The server gave up on the request early; its reason is still waiting to be read.
        }
        // Half-close so the server sees the end of the request even if the newline was lost.
        shutdown(fd, SHUT_WR)
        return try SocketIO.readLine(fd, limit: ControlLimits.maxResponseBytes,
                                     until: Deadline(seconds: responseTimeout), doing: "waiting for a response")
    }
}

// MARK: - Server core

/// Accepts connections on a Unix socket and answers each request through `handler`.
/// Socket I/O runs on private queues; `handler` is free to hop wherever it needs.
public final class ControlSocketServer: @unchecked Sendable {
    public typealias Handler = @Sendable (ControlRequest) async -> ControlResponse

    public let socketPath: String
    private let maxRequestBytes: Int
    private let ioTimeout: TimeInterval
    private let idleTimeout: TimeInterval
    private let allowedUID: uid_t
    private let maxConnections: Int
    private let handler: Handler

    private let acceptQueue = DispatchQueue(label: OxtunIdentifiers.appBundleID + ".control.accept")
    private let workQueue = DispatchQueue(label: OxtunIdentifiers.appBundleID + ".control.work", attributes: .concurrent)
    private let lock = NSLock()
    private var source: DispatchSourceRead?
    /// Held (flock) for as long as this instance owns the socket path.
    private var lockFile: Int32 = -1
    /// Device and inode of the socket file this instance created.
    private var boundFile: (device: dev_t, inode: ino_t)?
    private var activeConnections = 0
    /// Connections that have not sent anything yet, oldest first.
    private var idleConnections: [Int32] = []
    /// Accepted while every slot was taken; served when one frees. Until then nothing more is
    /// accepted (the source is suspended) and the kernel holds further clients in its backlog.
    private var waiting: Int32?
    static let notUnderstood = "\(OxtunProduct.name) didn't understand the request. Update \(OxtunProduct.name) and \(OxtunProduct.commandName) so their versions match."

    /// - Parameters:
    ///   - ioTimeout: for reading a request once it has started, and for writing the reply.
    ///   - idleTimeout: how long a connection may stay silent before its first byte.
    ///   - allowedUID: a parameter only so tests can exercise the rejection path.
    ///   - maxConnections: connections served at once, each holding a thread while it waits;
    ///     a parameter only so tests can fill the server cheaply.
    public init(socketPath: String, maxRequestBytes: Int = ControlLimits.maxMessageBytes,
                ioTimeout: TimeInterval = 10, idleTimeout: TimeInterval = 2, allowedUID: uid_t = geteuid(),
                maxConnections: Int = 32, handler: @escaping Handler) {
        self.socketPath = socketPath
        self.maxRequestBytes = maxRequestBytes
        self.ioTimeout = ioTimeout
        self.idleTimeout = idleTimeout
        self.allowedUID = allowedUID
        self.maxConnections = maxConnections
        self.handler = handler
    }

    deinit { stop() }

    public func start() throws {
        lock.lock(); defer { lock.unlock() }
        guard source == nil else { return }

        try Self.preparePrivateDirectory(URL(fileURLWithPath: socketPath).deletingLastPathComponent().path)

        // One owner per socket path. The lock dies with the process, so it cannot go stale.
        let lockFile = open(socketPath + ".lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lockFile >= 0 else { throw ControlTransportError.io(operation: "open", code: errno) }
        guard flock(lockFile, LOCK_EX | LOCK_NB) == 0 else {
            close(lockFile)
            throw ControlTransportError.alreadyRunning(socketPath)
        }

        let fd: Int32
        var info = stat()
        do {
            // Holding the lock means a socket file found here is a leftover from a dead owner.
            if lstat(socketPath, &info) == 0 {
                guard info.st_mode & S_IFMT == S_IFSOCK else {
                    throw ControlTransportError.io(operation: "bind", code: EEXIST)
                }
                unlink(socketPath)
            }
            fd = try SocketIO.makeSocket()
        } catch {
            close(lockFile)
            throw error
        }
        do {
            guard try SocketIO.withAddress(socketPath, { bind(fd, $0, $1) }) == 0 else {
                throw ControlTransportError.io(operation: "bind", code: errno)
            }
            // The uid check on each connection is the real gate; this just narrows the file mode.
            guard chmod(socketPath, 0o600) == 0 else { throw ControlTransportError.io(operation: "chmod", code: errno) }
            guard listen(fd, SOMAXCONN) == 0 else { throw ControlTransportError.io(operation: "listen", code: errno) }
            guard lstat(socketPath, &info) == 0 else { throw ControlTransportError.io(operation: "lstat", code: errno) }
        } catch {
            close(fd)
            close(lockFile)
            throw error
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
        source.setEventHandler { [weak self] in self?.acceptPending(on: fd) }
        source.setCancelHandler { close(fd) }
        self.source = source
        self.lockFile = lockFile
        boundFile = (info.st_dev, info.st_ino)
        source.resume()
    }

    public func stop() {
        lock.lock(); defer { lock.unlock() }
        guard let source else { return }
        // Only remove the file this instance made; the path may have been taken over since.
        var info = stat()
        if let boundFile, lstat(socketPath, &info) == 0, info.st_dev == boundFile.device, info.st_ino == boundFile.inode {
            unlink(socketPath)
        }
        source.cancel()
        if let waiting {
            close(waiting)
            self.waiting = nil
            // A suspended source never runs its cancel handler, which closes the listener.
            source.resume()
        }
        // Unlock explicitly: a child process being spawned at this moment can briefly hold a
        // copy of the descriptor, and closing ours alone would leave the lock with it.
        // The lock file itself stays: removing it would let two owners lock different files.
        flock(lockFile, LOCK_UN)
        close(lockFile)
        self.source = nil
        lockFile = -1
        boundFile = nil
    }

    /// Makes sure `path` is a real directory (not a link to one), owned by this
    /// user and closed to everyone else. Creates it if missing; never loosens or
    /// repairs one that something else made.
    private static func preparePrivateDirectory(_ path: String) throws {
        var info = stat()
        if lstat(path, &info) != 0 {
            let parent = URL(fileURLWithPath: path).deletingLastPathComponent().path
            try? FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
            guard mkdir(path, 0o700) == 0 else { throw ControlTransportError.insecureDirectory(path) }
            // mkdir is subject to the umask; make the mode exact for the directory just made.
            guard chmod(path, 0o700) == 0, lstat(path, &info) == 0 else {
                throw ControlTransportError.insecureDirectory(path)
            }
        }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700 else {
            throw ControlTransportError.insecureDirectory(path)
        }
    }

    private func acceptPending(on listener: Int32) {
        while true {
            let fd = accept(listener, nil, nil)
            if fd < 0 {
                if errno == EINTR { continue }
                return
            }
            SocketIO.configure(fd)
            lock.lock()
            defer { lock.unlock() }
            guard source != nil else { close(fd); return }
            guard activeConnections < maxConnections else {
                // Full: hold this one back and stop accepting until a slot frees. If some connections
                // never spoke, drop the oldest so that happens now; its worker wakes on the shutdown.
                waiting = fd
                if !idleConnections.isEmpty { shutdown(idleConnections.removeFirst(), SHUT_RDWR) }
                source?.suspend()
                return
            }
            admit(fd)
        }
    }

    /// Call with `lock` held.
    private func admit(_ fd: Int32) {
        activeConnections += 1
        idleConnections.append(fd)
        workQueue.async { self.serve(fd) }
    }

    /// Called once a connection has spoken or is about to be closed. After this
    /// the descriptor is no longer a candidate for shedding, so it is safe to close.
    private func noLongerIdle(_ fd: Int32) {
        lock.lock()
        idleConnections.removeAll { $0 == fd }
        lock.unlock()
    }

    private func serve(_ fd: Int32) {
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0, uid == allowedUID else {
            return finish(fd, with: .failure(message: "Only the user who is running \(OxtunProduct.name) can control it."))
        }

        let line: Data
        do {
            try SocketIO.wait(fd, for: POLLIN, until: Deadline(seconds: idleTimeout), doing: "waiting for a request")
            noLongerIdle(fd)
            line = try SocketIO.readLine(fd, limit: maxRequestBytes, until: Deadline(seconds: ioTimeout),
                                         doing: "reading the request")
        } catch ControlTransportError.messageTooLarge {
            return finish(fd, with: .failure(message: "That is too much to send to \(OxtunProduct.name) at once. Use a smaller file."))
        } catch {
            return finish(fd, with: nil)
        }

        guard let request = try? WireCodec.decode(ControlRequest.self, from: line) else {
            return finish(fd, with: .failure(message: ControlSocketServer.notUnderstood))
        }
        Task {
            let response = await self.handler(request)
            self.workQueue.async { self.finish(fd, with: response) }
        }
    }

    private func finish(_ fd: Int32, with response: ControlResponse?) {
        noLongerIdle(fd)
        if let response {
            var frame = try? SocketIO.frame(response)
            if frame.map({ $0.count - 1 > ControlLimits.maxResponseBytes }) ?? true {
                frame = try? SocketIO.frame(ControlResponse.failure(message: frame == nil
                    ? "\(OxtunProduct.name) could not put its answer into words. Quit the app, open it again, then retry."
                    : "\(OxtunProduct.name)'s answer is larger than \(OxtunProduct.commandName) accepts."))
            }
            if let frame {
                try? SocketIO.writeAll(fd, frame, until: Deadline(seconds: ioTimeout), doing: "sending the response")
            }
        }
        close(fd)
        lock.lock()
        activeConnections -= 1
        if let next = waiting {
            waiting = nil
            admit(next)
            source?.resume()
        }
        lock.unlock()
    }
}
