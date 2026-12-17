import Foundation
import Security
import Testing
import OxtunKit
@testable import OxtunControl

@Suite struct TransportTests {
    @Test func roundTrip() async throws {
        let store = FakeStore()
        await MainActor.run { store.tunnels = [Fixtures.tunnel("home", up: true), Fixtures.tunnel("office")] }
        let server = try TestServer(store: store)
        let client = server.client

        let response = try await offload { try client.send(.list) }
        let expected = await store.tunnels
        // Dates travel as whole seconds, so compare what survives the wire.
        guard case .tunnels(let tunnels) = response else { Issue.record("expected tunnels, got \(response)"); return }
        #expect(tunnels.map(\.name) == ["home", "office"])
        #expect(tunnels[0].runtime?.stats == expected[0].runtime?.stats)
        #expect(tunnels[0].addresses == expected[0].addresses)
    }

    @Test func socketIsPrivate() async throws {
        let server = try TestServer(store: FakeStore())
        let attributes = try FileManager.default.attributesOfItem(atPath: server.socketPath)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    @Test func multiLinePayloadStaysOneLine() async throws {
        let store = FakeStore()
        let server = try TestServer(store: store)
        let client = server.client
        let request = ControlRequest.importConfig(name: "office", wgQuick: Fixtures.config() + "# \"quoted\"\r\n\ttab\n", replace: true)

        let response = try await offload { try client.send(request) }
        #expect(response == .ok(message: "Imported office"))
        #expect(await store.requests == [request])
    }

    @Test func malformedRequestsGetFailures() async throws {
        let server = try TestServer(store: FakeStore())
        let client = server.client
        for garbage in ["not json\n", "{\"nope\":{}}\n", "[1,2,3]\n", "\n", "{\"list\":{}", "\u{0}\u{1}\u{2}\n"] {
            let reply = try await offload { try client.exchange(Data(garbage.utf8)) }
            let response = try WireCodec.decode(ControlResponse.self, from: reply)
            #expect(response == .failure(message: ControlSocketServer.notUnderstood), "input: \(garbage.debugDescription)")
        }
        // Still serving afterwards.
        #expect(try await offload { try client.send(.list) } == .tunnels([]))
    }

    @Test func oversizeRequestIsRejected() async throws {
        let store = FakeStore()
        let server = try TestServer(store: store)
        let client = server.client

        let huge = Data(repeating: UInt8(ascii: "a"), count: ControlLimits.maxMessageBytes + 4096) + Data([0x0A])
        let reply = try await offload { try client.exchange(huge) }
        guard case .failure(let message) = try WireCodec.decode(ControlResponse.self, from: reply) else {
            Issue.record("expected a failure"); return
        }
        #expect(message.contains("too much"))
        #expect(await store.requests.isEmpty)

        // The client refuses to send one in the first place.
        let request = ControlRequest.importConfig(name: "big", wgQuick: String(repeating: "#", count: ControlLimits.maxMessageBytes), replace: false)
        await #expect(throws: ControlTransportError.messageTooLarge) { try await offload { try client.send(request) } }
    }

    // A real second user is not available in tests; the expected uid is swapped instead.
    @Test func otherUsersAreRejected() async throws {
        let store = FakeStore()
        let server = try TestServer(store: store, allowedUID: geteuid() + 1)
        let client = server.client
        let response = try await offload { try client.send(.list) }
        #expect(response == .failure(message: "Only the user who is running Oxtun can control it."))
        #expect(await store.requests.isEmpty)
    }

    @Test func staleSocketIsReplacedButLiveOneIsNot() async throws {
        let name = "oxt-" + UUID().uuidString.prefix(8)
        let first = try TestServer(store: FakeStore(), directoryName: name)
        let second = try TestServer(store: FakeStore(), directoryName: name, autostart: false)
        #expect(throws: ControlTransportError.alreadyRunning(first.socketPath)) { try second.server.start() }
        // The refusal left the owner's socket alone.
        let firstClient = first.client
        #expect(try await offload { try firstClient.send(.list) } == .tunnels([]))

        // Leave a dead socket file behind: bound, never listening, closed.
        first.server.stop()
        close(try RawSocket.bind(first.socketPath, listening: false))
        #expect(FileManager.default.fileExists(atPath: first.socketPath))

        try second.server.start()
        let client = second.client
        #expect(try await offload { try client.send(.list) } == .tunnels([]))
        second.server.stop()
        #expect(!FileManager.default.fileExists(atPath: second.socketPath))
    }

    @Test func stopLeavesASocketItDidNotCreate() async throws {
        let server = try TestServer(store: FakeStore())
        // Something else takes the path over while the server is running.
        unlink(server.socketPath)
        let usurper = try RawSocket.bind(server.socketPath)
        defer { close(usurper) }

        server.server.stop()
        #expect(FileManager.default.fileExists(atPath: server.socketPath))
    }

    @Test func directoryMustBePrivateAndReal() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("oxt-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func server(in directory: String) -> ControlSocketServer {
            ControlSocketServer(socketPath: root.appendingPathComponent(directory).appendingPathComponent("c.sock").path) { _ in .tunnels([]) }
        }
        func mode(_ directory: String) throws -> Int? {
            let attributes = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(directory).path)
            return (attributes[.posixPermissions] as? NSNumber)?.intValue
        }

        // Missing: created closed to everyone else, whatever the umask says.
        let previous = umask(0o022)
        let created = server(in: "new")
        try created.start()
        umask(previous)
        created.stop()
        #expect(try mode("new") == 0o700)

        // The folder above may be anyone's making and open to read: only the server's own directory counts.
        try FileManager.default.createDirectory(at: root.appendingPathComponent("shared"), withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o755])
        let nested = server(in: "shared/control")
        try nested.start()
        nested.stop()
        #expect(try mode("shared") == 0o755)
        #expect(try mode("shared/control") == 0o700)

        // Made by something else with a looser mode: refused, and not quietly tightened.
        try FileManager.default.createDirectory(at: root.appendingPathComponent("open"), withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o755])
        #expect(throws: ControlTransportError.insecureDirectory(root.appendingPathComponent("open").path)) {
            try server(in: "open").start()
        }
        #expect(try mode("open") == 0o755)

        // A link to a perfectly good directory is still not the directory.
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"),
                                                   withDestinationURL: root.appendingPathComponent("new"))
        #expect(throws: ControlTransportError.insecureDirectory(root.appendingPathComponent("link").path)) {
            try server(in: "link").start()
        }
    }

    @Test func regularFileAtSocketPathIsLeftAlone() async throws {
        let server = try TestServer(store: FakeStore(), autostart: false)
        try "keep me".write(toFile: server.socketPath, atomically: true, encoding: .utf8)
        #expect(throws: ControlTransportError.self) { try server.server.start() }
        #expect(try String(contentsOfFile: server.socketPath, encoding: .utf8) == "keep me")
    }

    @Test func overlongPathsAreAClearError() async throws {
        let name = "oxt-" + String(repeating: "long-", count: 20) + UUID().uuidString.prefix(8)
        let server = try TestServer(store: FakeStore(), directoryName: name, autostart: false)
        #expect(server.socketPath.utf8.count >= ControlLimits.socketPathCapacity)
        #expect(throws: ControlTransportError.pathTooLong(server.socketPath)) { try server.server.start() }
        let client = server.client
        await #expect(throws: ControlTransportError.pathTooLong(server.socketPath)) { try await offload { try client.send(.list) } }
    }

    @Test func missingServerIsReportedAsUnavailable() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("oxt-none-\(UUID().uuidString.prefix(8)).sock").path
        let client = ControlClient(socketPath: path, peerCheck: ControlPeer.requireSameUser)
        do {
            _ = try await offload { try client.send(.list) }
            Issue.record("expected an error")
        } catch let error as ControlTransportError {
            #expect(error.isUnavailable)
        }
    }

    @Test func silentAndVanishingClientsDoNotStallTheServer() async throws {
        let server = try TestServer(store: FakeStore(), idleTimeout: 0.3)
        let path = server.socketPath
        // One client connects and hangs up, another connects and never sends.
        let idle = try await offload { () -> Int32 in
            close(try RawSocket.connect(path))
            return try RawSocket.connect(path)
        }
        defer { close(idle) }

        let client = server.client
        #expect(try await offload { try client.send(.list) } == .tunnels([]))
        // The silent connection is dropped once the wait for its first byte runs out.
        #expect(try await offload { RawSocket.closedSilently(idle, within: 3000) })
    }

    @Test func aCrowdOfSilentConnectionsDoesNotLockClientsOut() async throws {
        // Long timeouts: only shedding can make room.
        let server = try TestServer(store: FakeStore(), ioTimeout: 30, idleTimeout: 30, maxConnections: 4)
        let path = server.socketPath
        let crowd = try await offload { try (0..<8).map { _ in try RawSocket.connect(path) } }
        defer { crowd.forEach { close($0) } }
        // Let the server take them all in before the real client arrives.
        try await Task.sleep(for: .milliseconds(300))

        let client = server.client
        let started = Date()
        #expect(try await offload { try client.send(.list) } == .tunnels([]))
        #expect(Date().timeIntervalSince(started) < 2)
        // The longest-waiting silent connection is the one that made way.
        #expect(try await offload { RawSocket.closedSilently(crowd[0], within: 1000) })
    }

    @Test func aFullServerHoldsTheNextClientUntilASlotFrees() async throws {
        // Every slot busy with a request that has started but not finished, so none can be shed.
        let server = try TestServer(store: FakeStore(), ioTimeout: 30, idleTimeout: 30, maxConnections: 4)
        let path = server.socketPath
        let busy = try await offload { try (0..<4).map { _ -> Int32 in
            let fd = try RawSocket.connect(path)
            _ = write(fd, "{", 1)
            return fd
        } }
        defer { busy.dropFirst().forEach { close($0) } }
        try await Task.sleep(for: .milliseconds(300))

        let client = server.client
        let answer = Task { try await offload { try client.send(.list) } }
        try await Task.sleep(for: .milliseconds(500))
        // Not admitted while full: the store has seen nothing.
        #expect(await server.store.requests.isEmpty)
        close(busy[0])
        #expect(try await answer.value == .tunnels([]))
    }

    // MARK: who is on the other end

    @Test func nothingIsSentToAnUnvettedListener() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("oxt-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("c.sock").path
        // An impostor that got to the socket path first.
        let impostor = try RawSocket.bind(path)
        defer { close(impostor) }
        let request = ControlRequest.importConfig(name: "office", wgQuick: Fixtures.config(), replace: false)

        // This test process has no signing team, exactly like any stray listener, so the
        // real check has nothing to match and must refuse; so must any check that throws.
        struct Refused: Error {}
        let checks: [(ControlClient.PeerCheck, any Error.Type)] = [
            (ControlPeer.requireApp, ControlTransportError.self),
            ({ _ in throw Refused() }, Refused.self),
        ]
        for (check, expected) in checks {
            let client = ControlClient(socketPath: path, peerCheck: check)
            do {
                _ = try await offload { try client.send(request) }
                Issue.record("the request was sent")
            } catch {
                #expect(type(of: error) == expected)
                if let error = error as? ControlTransportError { #expect(error == .untrustedPeer) }
            }
            let received = try await offload { () -> Bool in
                let connection = accept(impostor, nil, nil)
                defer { close(connection) }
                return !RawSocket.closedSilently(connection, within: 2000)
            }
            #expect(!received, "bytes reached the listener")
        }
    }

    @Test func sameUserCheckAcceptsThisUser() async throws {
        let server = try TestServer(store: FakeStore())
        let fd = try RawSocket.connect(server.socketPath)
        defer { close(fd) }
        #expect(throws: Never.self) { try ControlPeer.requireSameUser(fd) }
        #expect(throws: ControlTransportError.untrustedPeer) { try ControlPeer.requireApp(fd) }
    }

    @Test func peerCodeIsFoundAndHeldToTheRequirement() async throws {
        // The test server lives in this process, so the peer of any connection to it is this process.
        let server = try TestServer(store: FakeStore())
        let fd = try RawSocket.connect(server.socketPath)
        defer { close(fd) }
        #expect(ControlPeer.code(ofPeerOn: fd) != nil)

        // It meets its own designated requirement, so the lookup and the evaluation both work...
        var current: SecCode?
        var own: SecRequirement?
        #expect(SecCodeCopySelf([], &current) == errSecSuccess)
        var onDisk: SecStaticCode?
        #expect(SecCodeCopyStaticCode(try #require(current), [], &onDisk) == errSecSuccess)
        #expect(SecCodeCopyDesignatedRequirement(try #require(onDisk), [], &own) == errSecSuccess)
        #expect(ControlPeer.peer(on: fd, satisfies: try #require(own)))
        // ...and it is not the Oxtun app signed by some team, so that requirement turns it away.
        #expect(!ControlPeer.peer(on: fd, satisfies: try #require(ControlPeer.appRequirement(team: "ABCDE12345"))))
        // A descriptor that is not a connected socket has no peer to find.
        #expect(ControlPeer.code(ofPeerOn: STDIN_FILENO) == nil)
    }

    @Test func appRequirementOnlyAcceptsPlainTeamIdentifiers() {
        #expect(ControlPeer.appRequirement(team: "ABCDE12345") != nil)
        for hostile in ["", "A\" or anchor apple", "AB CD", "ABCDÉ", "A\"", "A*"] {
            #expect(ControlPeer.appRequirement(team: hostile) == nil, "accepted \(hostile)")
        }
        // Package tests run without a signing team, which is what makes requireApp refuse above.
        #expect(ControlPeer.ownTeamIdentifier == nil)
    }

    @Test func slowHandlerTimesOutOnTheClient() async throws {
        let store = FakeStore()
        await MainActor.run { store.delay = .seconds(2) }
        let server = try TestServer(store: store)
        let client = ControlClient(socketPath: server.socketPath, connectTimeout: 1, responseTimeout: 0.2, peerCheck: ControlPeer.requireSameUser)
        do {
            _ = try await offload { try client.send(.list) }
            Issue.record("expected a timeout")
        } catch let error as ControlTransportError {
            guard case .timedOut = error else { Issue.record("unexpected error \(error)"); return }
        }
    }

    @Test func concurrentClients() async throws {
        let store = FakeStore()
        await MainActor.run { store.tunnels = [Fixtures.tunnel("home")] }
        let server = try TestServer(store: store)
        let client = server.client
        try await withThrowingTaskGroup(of: ControlResponse.self) { group in
            for _ in 0..<24 { group.addTask { try await offload { try client.send(.status(tunnel: "home")) } } }
            for try await response in group {
                guard case .tunnels(let tunnels) = response else { Issue.record("unexpected \(response)"); continue }
                #expect(tunnels.map(\.name) == ["home"])
            }
        }
    }

    @Test func defaultLocation() {
        let path = ControlSocketLocation.defaultSocketPath
        #expect(path == NSHomeDirectory() + "/Library/Application Support/cc.oxtun.Oxtun/control/control.sock")
        #expect(path.utf8.count < ControlLimits.socketPathCapacity)
    }
}
