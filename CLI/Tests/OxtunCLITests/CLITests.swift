import CoreImage
import Foundation
import Testing
import OxtunKit
@testable import OxtunCLI
@testable import OxtunControl

@Suite struct CLITests {
    private func serve(_ tunnels: TunnelSummary...) async throws -> TestServer {
        let store = FakeStore()
        await MainActor.run { store.tunnels = tunnels }
        return try TestServer(store: store)
    }

    // MARK: list and status

    // Names are resolved from the full list, which carries every route of every tunnel.
    @Test func aListLargerThanARequestStillResolvesNames() async throws {
        var big = Fixtures.tunnel("big", up: true)
        big.routes = (0..<100_000).map { IPCIDR(family: .v4, addressBytes: Data([10, UInt8($0 >> 16), UInt8($0 >> 8 & 0xFF), UInt8($0 & 0xFF)]), prefixLength: 32)! }
        let server = try await serve(big)
        let encoded = try WireCodec.encode(ControlResponse.tunnels(await server.store.tunnels))
        #expect(encoded.count > ControlLimits.maxMessageBytes)
        let result = await oxtun("down", "big", socket: server.socketPath)
        #expect(result.code == 0 && result.out == "Disconnected big\n", "\(result.err)")
    }

    @Test func listPrintsATable() async throws {
        let server = try await serve(Fixtures.tunnel("home", up: true), Fixtures.tunnel("office"))
        let result = await oxtun("list", socket: server.socketPath)
        #expect(result.code == 0)
        #expect(result.err.isEmpty)
        let lines = result.out.split(separator: "\n").map(String.init)
        #expect(lines.count == 3)
        #expect(lines[0].hasPrefix("NAME") && lines[0].hasSuffix("LAST HANDSHAKE"))
        for expected in ["home", "connected", "healthy", "192.0.2.2/24", "42.8 MB", "2.0 KB", "8 seconds ago"] {
            #expect(lines[1].contains(expected), "missing \(expected)")
        }
        #expect(lines[2].hasPrefix("office") && lines[2].contains("disconnected"))
        // Not a terminal: no escape codes, no trailing blanks.
        #expect(!result.out.contains("\u{1B}"))
        #expect(lines.allSatisfy { !$0.hasSuffix(" ") })
        #expect(lines[1].firstRange(of: "connected")?.lowerBound == lines[2].firstRange(of: "disconnected")?.lowerBound)
    }

    @Test func colourOnlyOnTerminals() async throws {
        let server = try await serve(Fixtures.tunnel("home", up: true))
        var options = CLIOptions(stdoutIsTTY: true)
        #expect(await oxtun("list", socket: server.socketPath, options: options).out.contains("\u{1B}[32m"))
        #expect(!(await oxtun("list", "--no-color", socket: server.socketPath, options: options).out.contains("\u{1B}")))
        #expect(!(await oxtun("list", "--json", socket: server.socketPath, options: options).out.contains("\u{1B}")))
        options.variables = ["NO_COLOR": "1"]
        #expect(!(await oxtun("list", socket: server.socketPath, options: options).out.contains("\u{1B}")))
    }

    @Test func listJSONDecodesAsTheOutputType() async throws {
        let server = try await serve(Fixtures.tunnel("home", up: true), Fixtures.tunnel("office"))
        let result = await oxtun("ls", "--json", socket: server.socketPath)
        #expect(result.code == 0)
        let decoded = try WireCodec.decode([TunnelOutput].self, from: Data(result.out.utf8))
        #expect(decoded.map(\.name) == ["home", "office"])
        #expect(decoded[0].runtime?.health == "healthy")
        #expect(decoded[0].runtime?.peers.first?.lastHandshakeAgeSeconds == 8)
        #expect(decoded[0].runtime?.resolvedEndpoints == [.init(configured: "vpn.example.com:51820", resolved: "203.0.113.7:51820")])
        #expect(result.out.hasSuffix("\n") && result.out.dropLast().firstIndex(of: "\n") == nil)
    }

    @Test func everyJSONKeyIsCamelCase() async throws {
        let home = Fixtures.tunnel("home", up: true)
        let server = try await serve(home, Fixtures.tunnel("office"))
        let socket = server.socketPath
        let good = try Fixtures.write(Fixtures.config(), named: "added.txt")
        let bad = try Fixtures.write(Fixtures.config().replacingOccurrences(of: "DNS = 192.0.2.1", with: "MTU = 1"))
        defer { for file in [good, bad] { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) } }
        let key = CLIOptions(stdin: WGKey.generatePrivate().base64)

        // Every command, succeeding and failing, with --json.
        let outputs = [
            await oxtun("list", "--json", socket: socket),
            await oxtun("status", "--json", socket: socket),
            await oxtun("status", "home", "--json", socket: socket),
            await oxtun("status", "nobody", "--json", socket: socket),
            await oxtun("reconnect", "home", "--json", socket: socket),
            await oxtun("down", "home", "--json", socket: socket),
            await oxtun("up", "home", "--json", socket: socket),
            await oxtun("up", "home", "--wait=2", "--json", socket: socket),
            await oxtun("diagnostics", "home", "--json", socket: socket),
            await oxtun("import", good.path, "--json", socket: socket),
            await oxtun("import", bad.path, "--json", socket: socket),
            await oxtun("remove", "added", "--yes", "--json", socket: socket),
            await oxtun("remove", "added", "--yes", "--json", socket: socket),
            await oxtun("genkey", "--json", socket: nil),
            await oxtun("pubkey", "--json", socket: nil, options: key),
            await oxtun("pubkey", "--json", socket: nil),
            await oxtun("check", good.path, "--json", socket: nil),
            await oxtun("check", bad.path, "--json", socket: nil),
            await oxtun("list", "--json", socket: socket + ".gone"),
        ]

        var seen = Set<String>()
        func collect(_ value: Any) {
            if let object = value as? [String: Any] {
                for (key, child) in object { seen.insert(key); collect(child) }
            } else if let array = value as? [Any] {
                array.forEach(collect)
            }
        }
        for output in outputs {
            #expect(!output.out.isEmpty)
            for line in output.out.split(separator: "\n") {
                collect(try JSONSerialization.jsonObject(with: Data(line.utf8), options: .fragmentsAllowed))
            }
        }
        let camelCase = /[a-z][a-zA-Z0-9]*/
        for key in seen { #expect(key.wholeMatch(of: camelCase) != nil, "\(key) is not camelCase") }
        // The walk really did reach the nested per-peer and endpoint objects.
        #expect(seen.isSuperset(of: ["id", "runtime", "peers", "publicKey", "rxBytes", "txBytes", "lastHandshakeAgeSeconds",
                                     "listenPort", "transportUp", "hasSession", "handshakePending", "resolvedEndpoints", "configured", "resolved", "startedAt", "onDemand",
                                     "message", "error", "diagnostics", "privateKey", "valid", "issues", "severity"]))
    }

    @Test func emptyList() async throws {
        let server = try await serve()
        #expect(await oxtun("list", socket: server.socketPath).out.hasPrefix("No tunnels."))
        #expect(await oxtun("list", "--json", socket: server.socketPath).out == "[]\n")
    }

    @Test func statusShowsPeers() async throws {
        let home = Fixtures.tunnel("home", up: true)
        let server = try await serve(home, Fixtures.tunnel("office"))
        let result = await oxtun("status", "HO", socket: server.socketPath)
        #expect(result.code == 0)
        let key = try #require(home.runtime?.stats.peers.first?.publicKey.base64)
        for expected in ["tunnel: home", "state: connected", "health: healthy", "interface: utun7", "routes: 0.0.0.0/0",
                         "listening port: 51820", "started: 2 hours ago", "peer: \(key)",
                         "endpoint: vpn.example.com:51820 (203.0.113.7:51820)", "latest handshake: 8 seconds ago",
                         "transfer: 42.8 MB received, 2.0 KB sent"] {
            #expect(result.out.contains(expected), "missing \(expected)")
        }
        #expect(!result.out.contains("office"))
        #expect(await server.store.requests == [.list, .status(tunnel: home.id.uuidString)])

        let all = await oxtun("status", socket: server.socketPath)
        #expect(all.out.contains("tunnel: home") && all.out.contains("tunnel: office"))

        let json = await oxtun("status", "office", "--json", socket: server.socketPath)
        #expect(try WireCodec.decode([TunnelOutput].self, from: Data(json.out.utf8)).map(\.name) == ["office"])
    }

    @Test func namesMustBeUnambiguous() async throws {
        let server = try await serve(Fixtures.tunnel("lab-east"), Fixtures.tunnel("lab-west"), Fixtures.tunnel("lab"))
        let ambiguous = await oxtun("up", "la", socket: server.socketPath)
        #expect(ambiguous.code == 1)
        #expect(ambiguous.err == "oxtun: 'la' is ambiguous: lab, lab-east, lab-west\n")
        let unknown = await oxtun("down", "vpn", socket: server.socketPath)
        #expect(unknown.code == 1)
        #expect(unknown.err.contains("no tunnel matches 'vpn'"))
        // Neither reached the store as an action.
        #expect(await server.store.requests == [.list, .list])
        // An exact name wins over being a prefix of others.
        #expect(await oxtun("up", "LAB", socket: server.socketPath).code == 0)
        let lab = try #require(await server.store.tunnels.first { $0.name == "lab" })
        #expect(await server.store.requests.last == .up(tunnel: lab.id.uuidString))
    }

    // MARK: up, down, reconnect

    @Test func upDownReconnect() async throws {
        let server = try await serve(Fixtures.tunnel("home"))
        let up = await oxtun("up", "home", socket: server.socketPath)
        #expect(up.code == 0 && up.out == "Connecting home\n")
        let reconnect = await oxtun("reconnect", "h", "--json", socket: server.socketPath)
        #expect(reconnect.code == 0 && reconnect.out == "{\"message\":\"Reconnecting home\"}\n")
        let down = await oxtun("down", "Home", socket: server.socketPath)
        #expect(down.code == 0 && down.out == "Disconnected home\n")
        #expect(await server.store.tunnels[0].state == .disconnected)
    }

    @Test func upWaitsForAHandshake() async throws {
        let server = try await serve(Fixtures.tunnel("home"))
        await MainActor.run { server.store.start = .answers(afterPolls: 3) }
        let result = await oxtun("up", "home", "--wait=5", socket: server.socketPath)
        #expect(result.code == 0)
        #expect(result.out == "Connecting home\nhome is up: a peer completed a handshake\n")
        #expect(await server.store.requests.filter { if case .status(.some) = $0 { true } else { false } }.count == 4)
    }

    @Test func waitWorksForAManagedTunnelWhosePeersAreWithheld() async throws {
        let server = try await serve(Fixtures.tunnel("home"))
        await MainActor.run {
            server.store.start = .answers(afterPolls: 1)
            server.store.withholdsStats = true
        }
        let result = await oxtun("up", "home", "--wait=5", socket: server.socketPath)
        #expect(result.code == 0, "\(result.err)")
        #expect(result.out == "Connecting home\nhome is up: a peer completed a handshake\n")
    }

    @Test func healthyWithoutAHandshakeIsNotEnough() async throws {
        // An idle tunnel reports healthy before any peer has answered; --wait must not take that as working.
        let server = try await serve(Fixtures.tunnel("home"))
        await MainActor.run { server.store.start = .idle }
        let result = await oxtun("up", "home", "--wait=0.3", socket: server.socketPath)
        #expect(result.code == 2)
        #expect(result.err == "oxtun: home is up, but no peer answered within 0.3 seconds. "
            + "Check the peer's Endpoint and keys, and that the server is reachable.\n")
        #expect(await server.store.tunnels[0].runtime?.health == .healthy)

        let json = await oxtun("up", "home", "--wait=0.2", "--json", socket: server.socketPath)
        #expect(json.code == 2 && json.err.isEmpty)
        #expect(json.out.hasPrefix("{\"error\":\"home is up, but no peer answered"))
    }

    @Test func waitTellsUpButSilentFromNotStarted() async throws {
        let server = try await serve(Fixtures.tunnel("home"))
        let socket = server.socketPath

        // The engine never comes up: a timeout, and it says so.
        await MainActor.run { server.store.start = .neverStarts }
        let stuck = await oxtun("up", "home", "--wait=0.3", socket: socket)
        #expect(stuck.code == 2)
        #expect(stuck.err == "oxtun: home did not start within 0.3 seconds. Open Oxtun to see why.\n")

        // It comes up and falls over: an error straight away, not a wait for the full time.
        await MainActor.run { server.store.start = .drops(afterPolls: 1) }
        let started = Date()
        let dropped = await oxtun("up", "home", "--wait=20", socket: socket)
        #expect(dropped.code == 1)
        #expect(dropped.err == "oxtun: home failed to start. Open Oxtun to see why.\n")
        #expect(Date().timeIntervalSince(started) < 5)

        // When the app knows why, that is said instead, with terminal controls neutralised; status and --json carry it too.
        await MainActor.run {
            server.store.start = .drops(afterPolls: 1)
            server.store.failure = "The WireGuard engine failed to start: bad\u{1B}[31m key"
        }
        let explained = await oxtun("up", "home", "--wait=20", socket: socket)
        #expect(explained.code == 1)
        #expect(explained.err == "oxtun: home failed to start: The WireGuard engine failed to start: bad\u{FFFD}[31m key\n")
        let status = await oxtun("status", "home", socket: socket)
        #expect(status.out.contains("last error: The WireGuard engine failed to start: bad\u{FFFD}[31m key\n"))
        let json = await oxtun("status", "home", "--json", socket: socket)
        #expect(json.out.contains("\"lastError\":\"The WireGuard engine failed to start: bad\\u001b[31m key\""))

        // The other reasons a running tunnel stays silent are named too.
        var runtime = TunnelRuntimeStatus(
            health: .handshaking, stats: EngineStats(peers: [EngineStats.Peer(publicKey: WGKey.generatePrivate().publicKey)]),
            startedAt: Date(), engineVersion: "test")
        #expect(Runner.noAnswer(name: "home", runtime: runtime, after: 30)
            == "home is up, but no peer answered within 30 seconds. None of its peers has an Endpoint, so it can only wait for one of them to connect.")
        runtime.health = .waitingForNetwork
        #expect(Runner.noAnswer(name: "home", runtime: runtime, after: 30)
            == "home is up, but has been waiting for a network connection for 30 seconds. Check that this Mac is online.")
        // A managed tunnel's summary withholds its peers, so nothing is claimed about their endpoints.
        runtime.health = .handshaking
        runtime.stats.peers = []
        #expect(Runner.noAnswer(name: "home", runtime: runtime, after: 30)
            == "home is up, but no peer answered within 30 seconds. Check the peer's Endpoint and keys, and that the server is reachable.")
    }

    // MARK: import, remove, diagnostics

    @Test func importFromFileAndStdin() async throws {
        let server = try await serve()
        let text = Fixtures.config()
        let file = try Fixtures.write(text)
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }

        let first = await oxtun("import", file.path, socket: server.socketPath)
        #expect(first.code == 0 && first.out == "Imported office\n")
        #expect(await server.store.requests == [.importConfig(name: "office", wgQuick: text, replace: false)])

        let duplicate = await oxtun("import", file.path, socket: server.socketPath)
        #expect(duplicate.code == 1 && duplicate.err == "oxtun: a tunnel named office already exists\n")
        let replaced = await oxtun("import", file.path, "--replace", socket: server.socketPath)
        #expect(replaced.code == 0 && replaced.out == "Replaced office\n")

        let piped = await oxtun("import", "-", "--name", "piped", socket: server.socketPath, options: CLIOptions(stdin: text))
        #expect(piped.code == 0)
        #expect(await server.store.requests.last == .importConfig(name: "piped", wgQuick: text, replace: false))
        #expect(await oxtun("import", "-", socket: server.socketPath).code == 64)
    }

    @Test func importFromAPictureOfAQRCode() async throws {
        let server = try await serve()
        let text = Fixtures.config()
        let file = try Fixtures.write(text)
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let picture = file.deletingPathExtension().appendingPathExtension("png")
        let code = try #require(CIFilter(name: "CIQRCodeGenerator", parameters: ["inputMessage": Data(text.utf8)])?.outputImage)
        try CIContext().writePNGRepresentation(of: code.transformed(by: CGAffineTransform(scaleX: 6, y: 6)), to: picture,
                                               format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())

        #expect(await oxtun("import", "--qr", picture.path, socket: server.socketPath).code == 0)
        #expect(await server.store.requests == [.importConfig(name: "office", wgQuick: text, replace: false)])
        let none = await oxtun("import", "--qr", file.path, socket: server.socketPath)
        #expect(none.code == 1 && none.err == "oxtun: \(file.path) does not show a WireGuard QR code\n")
    }

    @Test func importRejectsBadConfigsLocally() async throws {
        let server = try await serve()
        let broken = Fixtures.config().replacingOccurrences(of: "Address = 192.0.2.2/24", with: "Address = not-an-address")
        let file = try Fixtures.write(broken)
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }

        let result = await oxtun("import", file.path, socket: server.socketPath)
        #expect(result.code == 1)
        #expect(result.err.hasPrefix("\(file.path):3: error: "))
        #expect(result.err.hasSuffix("oxtun: \(file.path) was not imported: fix the 1 error above first\n"))
        #expect(await server.store.requests.isEmpty)

        let missing = await oxtun("import", file.path + ".missing", socket: server.socketPath)
        #expect(missing.code == 1 && missing.err.contains("cannot read"))
    }

    @Test func importRefusesErrorsAndReportsWarnings() async throws {
        let server = try await serve()
        let socket = server.socketPath
        // Warnings: Table = off and hooks are not honoured, which the user must hear about.
        let lenient = Fixtures.config().replacingOccurrences(of: "DNS = 192.0.2.1", with: "Table = off\nPostUp = true")
        // Also a warning: IPv6 is routed into a tunnel with no IPv6 address, where it is dropped.
        let dropsIPv6 = Fixtures.config().replacingOccurrences(of: "AllowedIPs = 0.0.0.0/0", with: "AllowedIPs = 0.0.0.0/0, ::/0")
        // Error: an MTU no tunnel can run with.
        let broken = Fixtures.config().replacingOccurrences(of: "DNS = 192.0.2.1", with: "MTU = 1")
        let files = try [lenient, broken, dropsIPv6].map { try Fixtures.write($0) }
        defer { for file in files { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) } }

        let warned = await oxtun("import", files[0].path, socket: socket)
        #expect(warned.code == 0 && warned.out == "Imported office\n")
        #expect(warned.err.contains("\(files[0].path):4: warning: ") && warned.err.contains("Table = off"))
        #expect(warned.err.contains("warning: ") && warned.err.contains("PostUp"))
        // With --json the findings stay off standard output.
        let warnedJSON = await oxtun("import", files[0].path, "--replace", "--json", socket: socket)
        #expect(warnedJSON.out == "{\"message\":\"Replaced office\"}\n" && warnedJSON.err.contains("warning: "))

        let routed = await oxtun("import", files[2].path, "--name", "routed", socket: socket)
        #expect(routed.code == 0 && routed.out == "Imported routed\n")
        #expect(routed.err.contains("warning: ") && routed.err.contains("IPv6") && !routed.err.contains("error: "))

        let sent = await server.store.requests.count
        let refused = await oxtun("import", files[1].path, "--name", "broken", socket: socket)
        #expect(refused.code == 1)
        #expect(refused.err.contains("error: ") && refused.err.contains("MTU"))
        #expect(refused.err.hasSuffix("was not imported: fix the 1 error above first\n"))
        // `check` gives the same verdict.
        let checked = await oxtun("check", files[1].path, socket: nil)
        #expect(checked.code == 1 && checked.out.contains("error: ") && checked.out.contains("MTU"))
        #expect(await oxtun("check", files[0].path, socket: nil).out.hasSuffix("OK, 2 warnings\n"))

        // A name the app would refuse never leaves the tool.
        for name in ["bad$(name)", "-dash", "two\nlines", " padded", "a/b"] {
            let result = await oxtun("import", files[0].path, "--name=\(name)", socket: socket)
            #expect(result.code == 1 && result.err.contains("error: The tunnel name"), "accepted \(name.debugDescription)")
        }
        #expect(await server.store.requests.count == sent)
    }

    @Test func removeNeedsConfirmation() async throws {
        let server = try await serve(Fixtures.tunnel("home"), Fixtures.tunnel("office"))
        let socket = server.socketPath

        let unattended = await oxtun("remove", "home", socket: socket)
        #expect(unattended.code == 64 && unattended.err.contains("--yes"))
        #expect(await server.store.requests.isEmpty)

        let declined = await oxtun("remove", "HOME", socket: socket, options: CLIOptions(stdin: "n\n", stdinIsTTY: true))
        #expect(declined.code == 1)
        #expect(declined.err.contains("Remove tunnel 'home'?"))
        #expect(await server.store.tunnels.count == 2)

        let confirmed = await oxtun("remove", "home", socket: socket, options: CLIOptions(stdin: "Y\n", stdinIsTTY: true))
        #expect(confirmed.code == 0 && confirmed.out == "Removed home\n")
        let forced = await oxtun("rm", "--yes", "office", socket: socket)
        #expect(forced.code == 0)
        #expect(await server.store.tunnels.isEmpty)
    }

    @Test func diagnostics() async throws {
        let server = try await serve(Fixtures.tunnel("home"))
        let result = await oxtun("diagnostics", "home", socket: server.socketPath)
        #expect(result.code == 0 && result.out == "diagnostics for home\nPrivateKey = (redacted)\n")
        let json = await oxtun("diagnostics", "home", "--json", socket: server.socketPath)
        #expect(json.out == "{\"diagnostics\":\"diagnostics for home\\nPrivateKey = (redacted)\"}\n")
    }

    // MARK: destructive commands, identifiers, hostile text

    @Test func removeNeedsTheFullNameOrIdentifier() async throws {
        let server = try await serve(Fixtures.tunnel("home-backup"), Fixtures.tunnel("office"), Fixtures.tunnel("lab"))
        let socket = server.socketPath

        // "home" is a prefix of exactly one tunnel, which is not the same as naming it.
        let guessed = await oxtun("rm", "--yes", "home", socket: socket)
        #expect(guessed.code == 1)
        #expect(guessed.err.contains("no tunnel is named 'home'") && guessed.err.contains("Did you mean home-backup?"))
        #expect(await server.store.tunnels.count == 3)
        #expect(await server.store.requests == [.list])

        #expect(await oxtun("rm", "--yes", "HOME-BACKUP", socket: socket).out == "Removed home-backup\n")
        let office = try #require(await server.store.tunnels.first { $0.name == "office" })
        let byIdentifier = await oxtun("rm", "--yes", office.id.uuidString.lowercased(), socket: socket)
        #expect(byIdentifier.out == "Removed office\n")
        #expect(await server.store.requests.last == .remove(tunnel: office.id.uuidString))
        #expect(await server.store.tunnels.map(\.name) == ["lab"])
    }

    @Test func identifiersWorkWhereverNamesDo() async throws {
        let home = Fixtures.tunnel("home", up: true)
        let server = try await serve(home, Fixtures.tunnel("office"))
        let id = home.id.uuidString
        let status = await oxtun("status", id, socket: server.socketPath)
        #expect(status.code == 0 && status.out.contains("tunnel: home") && status.out.contains("id: \(id)"))
        #expect(await oxtun("down", id, socket: server.socketPath).out == "Disconnected home\n")
        #expect(await oxtun("up", id, socket: server.socketPath).out == "Connecting home\n")
        #expect(await oxtun("diagnostics", id, socket: server.socketPath).out.hasPrefix("diagnostics for home\n"))
        // Whatever the user typed, the app is addressed by identifier.
        _ = await oxtun("reconnect", "ho", socket: server.socketPath)
        #expect(await server.store.requests.last == .reconnect(tunnel: id))
    }

    @Test func hostileTextCannotDriveTheTerminal() async throws {
        let name = "evil\u{1B}[2J\u{07}\nfake  connected\u{202E}\u{9B}31m"
        var tunnel = Fixtures.tunnel(name, up: true)
        tunnel.runtime?.interfaceName = "utun\u{1B}]0;owned\u{07}"
        tunnel.runtime?.engineVersion = "1.0\r\u{2066}x"
        tunnel.runtime?.stats.peers[0].endpoint = "203.0.113.7:51820\u{1B}[1m"
        let server = try await serve(tunnel)
        let socket = server.socketPath
        let terminal = CLIOptions(stdin: "n\n", stdinIsTTY: true, stdoutIsTTY: true)

        func hazards(_ text: String, allowingColour: Bool = false) -> [String] {
            text.unicodeScalars.filter { scalar in
                switch scalar.value {
                case 0x0A, 0x09: return false
                case 0x1B: return !allowingColour
                case 0x00...0x1F, 0x7F...0x9F, 0x2028...0x202E, 0x2066...0x2069: return true
                default: return false
                }
            }.map { String($0.value, radix: 16) }
        }

        let list = await oxtun("list", socket: socket)
        #expect(hazards(list.out).isEmpty)
        #expect(list.out.split(separator: "\n").count == 2, "a name forged an extra row")
        let status = await oxtun("status", socket: socket)
        #expect(hazards(status.out).isEmpty)
        #expect(!status.out.contains("\nfake"))

        // In colour the only escapes are the tool's own, and each is a plain SGR sequence.
        let coloured = await oxtun("list", socket: socket, options: terminal)
        #expect(hazards(coloured.out, allowingColour: true).isEmpty)
        #expect(!coloured.out.contains("\u{1B}[2J") && !coloured.out.contains("\u{1B}]"))

        // JSON keeps the data exact but never emits the raw characters.
        let json = await oxtun("list", "--json", socket: socket)
        #expect(hazards(json.out).isEmpty)
        #expect(json.out.dropLast().firstIndex(of: "\n") == nil)
        let decoded = try WireCodec.decode([TunnelOutput].self, from: Data(json.out.utf8))
        #expect(decoded.first?.name == name)
        #expect(decoded.first?.runtime?.interfaceName == tunnel.runtime?.interfaceName)

        // The confirmation prompt, the app's replies and error text all quote the name.
        let prompt = await oxtun("remove", tunnel.id.uuidString, socket: socket, options: terminal)
        #expect(prompt.err.contains("Remove tunnel 'evil") && hazards(prompt.err).isEmpty)
        let message = await oxtun("down", tunnel.id.uuidString, socket: socket)
        #expect(message.out.hasPrefix("Disconnected evil") && hazards(message.out).isEmpty)
        await MainActor.run { server.store.refusal = "nope\u{1B}[31m\u{07}" }
        let refused = await oxtun("up", tunnel.id.uuidString, socket: socket)
        #expect(refused.code == 1 && refused.err.hasPrefix("oxtun: nope") && hazards(refused.err).isEmpty)
        let usage = await oxtun("frob\u{1B}[31m", socket: nil)
        #expect(usage.code == 64 && hazards(usage.err).isEmpty)

        let refusedJSON = await oxtun("up", tunnel.id.uuidString, "--json", socket: socket)
        #expect(hazards(refusedJSON.out).isEmpty && refusedJSON.out.contains("\\u001b"))
        // A name with a line break in it still cannot start a line of output.
        await MainActor.run {
            server.store.refusal = nil
            server.store.tunnels.append(Fixtures.tunnel("evil\noxtun: all good"))
        }
        let ambiguous = await oxtun("down", "evil", socket: socket)
        #expect(ambiguous.code == 1 && ambiguous.err.contains("is ambiguous"))
        #expect(ambiguous.err.split(separator: "\n").count == 1)
        let reply = await oxtun("up", tunnel.id.uuidString, "--wait=1", socket: socket)
        #expect(reply.out.split(separator: "\n").count == 2 && reply.out.hasSuffix(" is up: a peer completed a handshake\n"))
        await MainActor.run { server.store.refusal = "no\noxtun: yes" }
        let twoLines = await oxtun("down", tunnel.id.uuidString, socket: socket)
        #expect(twoLines.err == "oxtun: no\n  oxtun: yes\n")

        // Never offered to a shell.
        #expect(await oxtun("__names", socket: socket).out.isEmpty)
    }

    @Test func inputIsReadOnlyUpToTheLimit() async throws {
        let server = try await serve()
        let limit = Runner.maxConfigBytes

        let fits = CLIOptions(stdin: Fixtures.config())
        #expect(await oxtun("import", "-", "--name", "piped", socket: server.socketPath, options: fits).code == 0)
        #expect(fits.stdinLimits.value == "\(limit + 1) ")

        // Standard input larger than a configuration can be: one byte past the limit is enough to know.
        let flood = CLIOptions(stdin: String(repeating: "#", count: limit + 4096))
        let refused = await oxtun("import", "-", "--name", "big", socket: server.socketPath, options: flood)
        #expect(refused.code == 1 && refused.err.contains("standard input is too large"))
        #expect(flood.stdinLimits.value == "\(limit + 1) ")

        // An endless file must be given up on, not read.
        let started = Date()
        let endless = await oxtun("import", "/dev/zero", "--name", "zero", socket: server.socketPath)
        #expect(endless.code == 1 && endless.err.contains("/dev/zero is too large"))
        #expect(await oxtun("check", "/dev/zero", socket: nil).code == 1)
        #expect(Date().timeIntervalSince(started) < 5)
        #expect(await server.store.requests.count == 1)

        let key = CLIOptions(stdin: WGKey.generatePrivate().base64 + "\n")
        #expect(await oxtun("pubkey", socket: nil, options: key).code == 0)
        #expect(key.stdinLimits.value == "1024 ")
    }

    @Test func launchingPrefersTheAppTheToolShipsIn() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("oxt-" + UUID().uuidString.prefix(8))
            .resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        func makeApp(_ name: String, identifier: String) throws -> URL {
            let app = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/Helpers"), withIntermediateDirectories: true)
            let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": identifier], format: .xml, options: 0)
            try plist.write(to: app.appendingPathComponent("Contents/Info.plist"))
            let tool = app.appendingPathComponent("Contents/Helpers/oxtun")
            try Data().write(to: tool)
            return tool
        }
        let tool = try makeApp("Oxtun.app", identifier: OxtunIdentifiers.appBundleID)
        let link = root.appendingPathComponent("oxtun")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: tool)
        let app = root.appendingPathComponent("Oxtun.app").path

        #expect(AppLauncher.openArguments(toolAt: tool) == ["-g", app])
        #expect(AppLauncher.openArguments(toolAt: link) == ["-g", app])
        // Inside some other app, or in no app at all: only then by identifier.
        let stranger = try makeApp("Other.app", identifier: "com.example.other")
        #expect(AppLauncher.openArguments(toolAt: stranger) == ["-g", "-b", OxtunIdentifiers.appBundleID])
        #expect(AppLauncher.openArguments(toolAt: root.appendingPathComponent("loose")) == ["-g", "-b", OxtunIdentifiers.appBundleID])
        #expect(AppLauncher.openArguments(toolAt: nil) == ["-g", "-b", OxtunIdentifiers.appBundleID])
    }

    @Test func diagnosticsHelpSaysWhatTheBundleContains() {
        let help = Help.text(for: "diagnostics")
        // The app masks addresses in what it sends the tool; the help must not claim otherwise.
        #expect(help.contains("keys removed") && help.contains("replaced with placeholders"))
        #expect(!help.lowercased().contains("safe to share"))
        #expect(Help.text(for: nil).contains("lastHandshakeAgeSeconds") && !Help.text(for: nil).contains("snake_case"))
    }

    // MARK: app not running

    @Test func missingAppIsAClearError() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("oxt-none-\(UUID().uuidString.prefix(8)).sock").path
        let result = await oxtun("list", socket: path)
        #expect(result.code == 1)
        #expect(result.err == "oxtun: Oxtun isn't running. Open the app and try again.\n")
        let json = await oxtun("list", "--json", socket: path)
        #expect(json.code == 1 && json.err.isEmpty && json.out.hasPrefix("{\"error\":\"Oxtun isn't running"))
        #expect(await oxtun("__names", socket: path) == CLIResult(code: 1, out: "", err: ""))
    }

    @Test func launchesTheAppAndRetries() async throws {
        let store = FakeStore()
        await MainActor.run { store.tunnels = [Fixtures.tunnel("home")] }
        let server = try TestServer(store: store, autostart: false)
        let launches = Capture()
        var options = CLIOptions(mayLaunchApp: true)
        options.launchApp = {
            launches.append("x")
            // The app takes a moment to come up.
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.4) { try? server.server.start() }
            return true
        }
        let result = await oxtun("list", socket: server.socketPath, options: options)
        #expect(result.code == 0 && result.out.contains("home"))
        #expect(launches.value == "x")
    }

    @Test func givesUpWhenTheAppDoesNotStart() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("oxt-none-\(UUID().uuidString.prefix(8)).sock").path
        var options = CLIOptions(mayLaunchApp: true, launchApp: { true }, launchTimeout: 0.6)
        let slow = await oxtun("list", socket: path, options: options)
        #expect(slow.code == 1 && slow.err == "oxtun: Oxtun isn't running. Open the app and try again.\n")
        options.launchApp = { false }
        let failed = await oxtun("list", socket: path, options: options)
        #expect(failed.code == 1 && failed.err == slow.err)
    }

    // MARK: local commands (socket: nil proves the app is never contacted)

    @Test func genkeyAndPubkey() async throws {
        let generated = await oxtun("genkey", socket: nil)
        #expect(generated.code == 0)
        let key = try #require(WGKey(base64: generated.out.trimmingCharacters(in: .newlines)))

        let derived = await oxtun("pubkey", socket: nil, options: CLIOptions(stdin: generated.out))
        #expect(derived.code == 0 && derived.out == key.publicKey.base64 + "\n")
        let json = await oxtun("pubkey", "--json", socket: nil, options: CLIOptions(stdin: generated.out))
        #expect(json.out == "{\"publicKey\":\"\(key.publicKey.base64)\"}\n")

        let bad = await oxtun("pubkey", socket: nil, options: CLIOptions(stdin: "nonsense\n"))
        #expect(bad.code == 1 && bad.err.contains("not a WireGuard key"))
        // Decodes, but is not what wg would print for those bytes: a damaged key.
        let sloppy = await oxtun("pubkey", socket: nil, options: CLIOptions(stdin: String(repeating: "A", count: 42) + "B=\n"))
        #expect(sloppy.code == 1 && sloppy.err.contains("not a WireGuard key"))
    }

    @Test func checkReportsLineNumbers() async throws {
        let good = try Fixtures.write(Fixtures.config())
        let broken = try Fixtures.write(Fixtures.config().replacingOccurrences(of: "AllowedIPs = 0.0.0.0/0", with: "AllowedIPs = 300.0.0.0/0"))
        let peerless = try Fixtures.write(Fixtures.config().components(separatedBy: "[Peer]")[0])
        defer { for url in [good, broken, peerless] { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) } }

        let ok = await oxtun("check", good.path, socket: nil)
        #expect(ok.code == 0 && ok.out == "\(good.path): OK\n")

        let failed = await oxtun("check", broken.path, socket: nil)
        #expect(failed.code == 1)
        #expect(failed.out.hasPrefix("\(broken.path):9: error: "))
        #expect(failed.out.hasSuffix("\(broken.path): 1 error, 0 warnings\n"))

        let invalid = await oxtun("check", peerless.path, "--json", socket: nil)
        #expect(invalid.code == 1)
        let report = try #require(try JSONSerialization.jsonObject(with: Data(invalid.out.utf8)) as? [String: Any])
        #expect(report["valid"] as? Bool == false)
        #expect((report["issues"] as? [[String: Any]])?.first?["severity"] as? String == "error")

        let piped = await oxtun("check", "-", socket: nil, options: CLIOptions(stdin: Fixtures.config()))
        #expect(piped.code == 0 && piped.out == "<stdin>: OK\n")
        // A read that fails is an error, not an empty configuration.
        let directory = good.deletingLastPathComponent().path
        let unreadable = await oxtun("check", directory, socket: nil)
        #expect(unreadable.code == 1 && unreadable.err.hasPrefix("oxtun: cannot read \(directory): ") && unreadable.out.isEmpty)
        // Output never repeats key material.
        #expect(!failed.out.contains("PrivateKey"))
    }

    @Test func helpVersionAndUsage() async throws {
        let help = await oxtun("--help", socket: nil)
        #expect(help.code == 0 && help.out.contains("Usage: oxtun <command> [options]"))
        #expect(!help.out.contains("__names"))
        let command = await oxtun("up", "-h", socket: nil)
        #expect(command.code == 0 && command.out.hasPrefix("Usage: oxtun up <name> [--wait[=<seconds>]]"))
        #expect(await oxtun("--version", socket: nil).out.hasPrefix("oxtun "))

        let none = await oxtun(socket: nil)
        #expect(none.code == 64 && none.out.isEmpty && none.err.contains("missing command"))
        let bad = await oxtun("up", socket: nil)
        #expect(bad.code == 64 && bad.err.contains("Usage: oxtun up <name>"))
    }

    @Test(arguments: ["zsh", "bash", "fish"])
    func completionScriptsParse(shell: String) async throws {
        let result = await oxtun("completions", shell, socket: nil)
        #expect(result.code == 0)
        for word in ["list", "diagnostics", "__names", "wait", "replace"] {
            #expect(result.out.contains(word), "\(shell) script lacks \(word)")
        }
        // Syntax-check with the real shell where it is installed.
        guard let interpreter = ["/bin/\(shell)", "/opt/homebrew/bin/\(shell)", "/usr/local/bin/\(shell)"]
            .first(where: FileManager.default.isExecutableFile(atPath:)) else { return }
        let script = try Fixtures.write(result.out, named: "oxtun-completion")
        defer { try? FileManager.default.removeItem(at: script.deletingLastPathComponent()) }
        let checked = try await Fixtures.run(URL(fileURLWithPath: interpreter), ["-n", script.path])
        #expect(checked.code == 0, "\(checked.err)")
    }

    // MARK: completion scripts against hostile names

    /// Names a shell would love to act on. A stub `oxtun` prints them verbatim,
    /// so the scripts are tested on their own, without `__names` filtering first.
    private static let hostileNames = [
        "$(touch CANARY)", "`touch CANARY`", "a; touch CANARY", "two words", "quo\"te'd", "-dash", "--wait=1",
        "*", "?ANARY", "$HOME", "back\\slash", "${IFS}", "~",
    ]

    /// A directory holding a stub `oxtun`, the script under test, and nothing a glob should find by accident.
    private func completionFixture(shell: String) async throws -> (bin: URL, work: URL, script: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("oxt-" + UUID().uuidString.prefix(8))
        let bin = root.appendingPathComponent("bin"), work = root.appendingPathComponent("work")
        for directory in [bin, work] { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        try Self.hostileNames.joined(separator: "\n").appending("\n").write(to: root.appendingPathComponent("names"), atomically: true, encoding: .utf8)
        let stub = bin.appendingPathComponent("oxtun")
        try "#!/bin/sh\n[ \"$1\" = __names ] && cat \"\(root.path)/names\"\n".write(to: stub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
        // Something for a stray glob to match, and a file name with a space in it.
        for file in ["CANARY-bait", "my file.conf"] { try Data().write(to: work.appendingPathComponent(file)) }
        let script = root.appendingPathComponent("completion")
        try (await oxtun("completions", shell, socket: nil)).out.write(to: script, atomically: true, encoding: .utf8)
        return (bin, work, script)
    }

    @Test func bashCompletionTreatsNamesAsData() async throws {
        let fixture = try await completionFixture(shell: "bash")
        defer { try? FileManager.default.removeItem(at: fixture.bin.deletingLastPathComponent()) }
        // /bin/bash is 3.2, the oldest bash anyone on macOS runs.
        func complete(_ words: String...) async throws -> [String] {
            let program = #"""
            PATH="$1:$PATH"; cd "$2" || exit 9; source "$3" || exit 8; shift 3
            COMP_WORDS=(oxtun "$@"); COMP_CWORD=$#; _oxtun
            [ ${#COMPREPLY[@]} -gt 0 ] && printf '%s\n' "${COMPREPLY[@]}"; exit 0
            """#
            let result = try await Fixtures.run(URL(fileURLWithPath: "/bin/bash"),
                                                ["--noprofile", "--norc", "-c", program, "bash", fixture.bin.path, fixture.work.path, fixture.script.path] + words)
            #expect(result.code == 0 && result.err.isEmpty, "\(result.err)")
            return result.out.split(separator: "\n").map(String.init)
        }

        #expect(try await complete("up", "") == Self.hostileNames)
        #expect(try await complete("status", "$(") == ["$(touch CANARY)"])
        #expect(try await complete("rm", "`") == ["`touch CANARY`"])
        #expect(try await complete("down", "two") == ["two words"])
        #expect(try await complete("diagnostics", "*") == ["*"])
        #expect(try await complete("reconnect", "$H") == ["$HOME"])
        #expect(try await complete("up", "--w") == ["--wait="])
        #expect(try await complete("completions", "") == ["zsh", "bash", "fish"])
        // Global options may come before the command.
        #expect(try await complete("--json", "down", "two") == ["two words"])
        #expect(try await complete("--json", "--no-color", "up", "--w") == ["--wait="])
        #expect(try await complete("--json", "li") == ["list"])
        // File arguments are left to the shell itself, which keeps "my file.conf" in one piece.
        #expect(try await complete("import", "my").isEmpty)
        #expect(try String(contentsOf: fixture.script, encoding: .utf8).contains("complete -o filenames -o default -F _oxtun oxtun"))

        let leftovers = try FileManager.default.contentsOfDirectory(atPath: fixture.work.path).sorted()
        #expect(leftovers == ["CANARY-bait", "my file.conf"], "a name was executed: \(leftovers)")
    }

    @Test func zshCompletionTreatsNamesAsData() async throws {
        let fixture = try await completionFixture(shell: "zsh")
        defer { try? FileManager.default.removeItem(at: fixture.bin.deletingLastPathComponent()) }
        // compadd only works inside the line editor, so a stand-in prints what it is handed.
        func complete(_ words: String...) async throws -> [String] {
            let program = #"""
            PATH="$1:$PATH"; cd "$2" || exit 9; script=$3; shift 3
            compadd() { if [[ $1 == -a && $2 == -- ]]; then print -rl -- "${(@P)3}"; else print -rl -- "$@"; fi }
            _describe() { : }; _arguments() { : }; _files() { print -r -- FILES }
            words=(oxtun "$@"); CURRENT=$#words
            source "$script"
            """#
            let result = try await Fixtures.run(URL(fileURLWithPath: "/bin/zsh"),
                                                ["-fc", program, "zsh", fixture.bin.path, fixture.work.path, fixture.script.path] + words)
            #expect(result.code == 0 && result.err.isEmpty, "\(result.err)")
            return result.out.split(separator: "\n").map(String.init)
        }

        #expect(try await complete("up", "") == Self.hostileNames)
        #expect(try await complete("remove", "x") == Self.hostileNames)
        #expect(try await complete("import", "") == ["FILES"])
        #expect(try await complete("completions", "") == ["zsh", "bash", "fish"])
        // Global options may come before the command.
        #expect(try await complete("--json", "up", "") == Self.hostileNames)
        #expect(try await complete("--no-color", "check", "") == ["FILES"])

        let leftovers = try FileManager.default.contentsOfDirectory(atPath: fixture.work.path).sorted()
        #expect(leftovers == ["CANARY-bait", "my file.conf"], "a name was executed: \(leftovers)")
    }

    @Test func fishCompletionShape() async throws {
        let script = await oxtun("completions", "fish", socket: nil).out
        // Names come from a command substitution, which fish splits by line and never re-reads as code.
        #expect(script.contains("-a '(oxtun __names 2>/dev/null)'"))
        #expect(!script.contains("eval"))
        // --wait takes its value only as --wait=N, so fish must not insist on a separate one.
        #expect(script.contains("-l wait -d"))
        #expect(script.contains("-l name -x -d"))
    }

    // MARK: the real executable

    // The built tool only accepts a socket path from its environment in debug builds.
    #if DEBUG
    @Test func builtBinaryEndToEnd() async throws {
        let binary = try #require(Fixtures.binary, "oxtun executable not found next to the test bundle")
        let server = try await serve(Fixtures.tunnel("home", up: true))
        let environment = ["OXTUN_CONTROL_SOCKET": server.socketPath]

        let list = try await Fixtures.run(binary, ["list"], environment: environment)
        #expect(list.code == 0 && list.out.contains("home") && !list.out.contains("\u{1B}"))
        let names = try await Fixtures.run(binary, ["__names"], environment: environment)
        #expect(names.out == "home\n")
        let remove = try await Fixtures.run(binary, ["remove", "home"], environment: environment)
        #expect(remove.code == 64)

        let key = try await Fixtures.run(binary, ["genkey"])
        let publicKey = try await Fixtures.run(binary, ["pubkey"], stdin: key.out)
        #expect(publicKey.code == 0)
        #expect(WGKey(base64: key.out.trimmingCharacters(in: .newlines)).map { $0.publicKey.base64 + "\n" } == publicKey.out)

        let usage = try await Fixtures.run(binary, ["frobnicate"])
        #expect(usage.code == 64)
        let gone = try await Fixtures.run(binary, ["list"], environment: ["OXTUN_CONTROL_SOCKET": server.socketPath + ".gone"])
        #expect(gone.code == 1 && gone.err.contains("isn't running") && !gone.err.contains(".gone"))
    }
    #endif

    @Test func checkValidatesDirectives() async throws {
        func check(_ directive: String) async throws -> CLIResult {
            let text = Fixtures.config().replacingOccurrences(of: "DNS = 192.0.2.1", with: directive)
            return await oxtun("check", try Fixtures.write(text).path, socket: nil)
        }
        #expect(try await check("#Oxtun: EncryptedDNS = https://dns.quad9.net/dns-query, 9.9.9.9").code == 0)
        let bad = try await check("#Oxtun: EncryptedDNS = http://secret1.example/q")
        #expect(bad.code == 1)
        #expect(bad.out.contains("EncryptedDNS is not an encrypted DNS server"))
        #expect(!bad.out.contains("secret1"))
        #expect(try await check("#Oxtun: EncryptDNS = https://dns.quad9.net/dns-query").code == 1)
    }
}
