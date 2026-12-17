import Foundation
import Testing
import OxtunKit

@Suite struct KeyTests {
    // Private/public pairs from RFC 7748 section 6.1, plus edge scalars computed with an
    // independent Montgomery-ladder implementation.
    @Test(arguments: [
        ("77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a",
         "8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a"),
        ("5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb",
         "de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f"),
        ("0000000000000000000000000000000000000000000000000000000000000000",
         "2fe57da347cd62431528daac5fbb290730fff684afc4cfc2ed90995f58cb3b74"),
        ("ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff",
         "847c0d2c375234f365e660955187a3735a0f7613d1609d3a6a4d8c53aeaa5a22"),
        ("0101010101010101010101010101010101010101010101010101010101010101",
         "a4e09292b651c278b9772c569f5fa9bb13d906b46ab68c9df9dc2b4409f8a209"),
    ])
    func publicKeyKnownAnswers(_ privateHex: String, _ publicHex: String) throws {
        let privateKey = try #require(WGKey(rawValue: hexData(privateHex)))
        #expect(privateKey.publicKey.rawValue == hexData(publicHex))
    }

    @Test func generatedKeysAreClampedAndDistinct() {
        let a = WGKey.generatePrivate()
        let b = WGKey.generatePrivate()
        #expect(a != b)
        for key in [a, b] {
            let bytes = Array(key.rawValue)
            #expect(bytes.count == 32)
            #expect(bytes[0] & 7 == 0)
            #expect(bytes[31] & 0x80 == 0)
            #expect(bytes[31] & 0x40 == 0x40)
            #expect(key.publicKey != key)
            #expect(WGKey(base64: key.base64) == key)
        }
    }

    @Test func publicKeyWorksOnDataSlice() throws {
        let padded = Data([0xEE]) + hexData("77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a")
        let key = try #require(WGKey(rawValue: padded[1...]))
        #expect(key.publicKey.rawValue == hexData("8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a"))
    }

    @Test func descriptionNeverShowsKeyMaterial() {
        let key = testKey(9)
        #expect("\(key)" == "WGKey(redacted)")
        #expect(!String(describing: [key]).contains(key.base64))
    }

    // dump() and debugPrint() reflect over stored properties unless told otherwise.
    @Test func reflectionNeverShowsKeyMaterial() {
        let key = testKey(9)
        let config = TunnelConfig(name: "x", interface: InterfaceConfig(privateKey: key),
                                  peers: [PeerConfig(publicKey: testKey(8), presharedKey: testKey(7))])
        var outputs: [String] = []
        for value in [key as Any, config as Any, [key] as Any, Optional(key) as Any] {
            var dumped = ""
            dump(value, to: &dumped)
            var debugged = ""
            debugPrint(value, to: &debugged)
            outputs += [dumped, debugged, String(reflecting: value)]
        }
        #expect(Mirror(reflecting: key).children.isEmpty)
        #expect(String(reflecting: key) == "WGKey(redacted)")
        for output in outputs {
            #expect(output.contains("redacted"))
            for seed: UInt8 in 7...9 {
                let secret = testKey(seed)
                #expect(!output.contains(secret.base64))
                #expect(!output.contains(secret.base64.prefix(12)))
                #expect(!output.contains(secret.rawValue.map { String(format: "%02x", $0) }.joined().prefix(12)))
                // Data's own description: a byte list such as "[9, 16, 23".
                #expect(!output.contains(secret.rawValue.prefix(4).map(String.init).joined(separator: ", ")))
            }
        }
    }
}

@Suite struct RedactorTests {
    @Test func redactsKeys() {
        let key = testKey(3).base64
        #expect(Redactor.redact("PrivateKey = \(key)") == "PrivateKey = (redacted)")
        #expect(Redactor.redact("PrivateKey=\(key)") == "PrivateKey=(redacted)")
        #expect(Redactor.redact(key) == "(redacted)")
        #expect(Redactor.redact("a \(key), \(key)\nb") == "a (redacted), (redacted)\nb")
        #expect(Redactor.redact("{\"public_key\":\"\(key)\"}") == "{\"public_key\":\"(redacted)\"}")
    }

    @Test func redactsKeysWithPlusAndSlash() throws {
        let key = try #require(WGKey(rawValue: Data(repeating: 0xFB, count: 32))).base64
        #expect(key.contains("+") || key.contains("/"))
        #expect(Redactor.redact("x \(key) y") == "x (redacted) y")
    }

    @Test func redactsKeyAtTheEndOfALongerRun() {
        let key = testKey(3).base64
        #expect(Redactor.redact("/var/keys/\(key)") == "/var/keys/(redacted)")
        #expect(Redactor.redact("AAAA" + key) == "AAAA(redacted)")
        #expect(Redactor.redact("psk+\(key) next") == "psk+(redacted) next")
    }

    @Test func redactsUnpaddedKeyStandingAlone() {
        let body = String(testKey(3).base64.dropLast())
        #expect(Redactor.redact(body) == "(redacted)")
        #expect(Redactor.redact("key: \(body), next") == "key: (redacted), next")
        #expect(Redactor.redact("\"\(body)\"") == "\"(redacted)\"")
    }

    @Test func redactsURLSafeKeys() throws {
        let key = try #require(WGKey(rawValue: Data(repeating: 0xFB, count: 32))).base64
        let urlSafe = key.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        #expect(urlSafe != key)
        #expect(Redactor.redact("k=\(urlSafe) x") == "k=(redacted) x")
        #expect(Redactor.redact(String(urlSafe.dropLast())) == "(redacted)")
    }

    @Test func redactsHexKeys() {
        let hex = testKey(3).rawValue.map { String(format: "%02x", $0) }.joined()
        #expect(hex.count == 64)
        #expect(Redactor.redact("private_key=\(hex)") == "private_key=(redacted)")
        #expect(Redactor.redact(hex.uppercased()) == "(redacted)")
        #expect(Redactor.redact("0x\(hex);") == "0x(redacted);")
        // Shorter hex (a SHA-1, a MAC address) is not a key.
        #expect(Redactor.redact(String(hex.prefix(40))) == String(hex.prefix(40)))
        // Inside a longer run: "/", "-" and letters past "f" are base64 characters too.
        #expect(Redactor.redact("/keys/\(hex)/revoke") == "/keys/(redacted)/revoke")
        #expect(Redactor.redact("\(hex)-peer") == "(redacted)-peer")
        #expect(Redactor.redact("x\(hex)z") == "x(redacted)z")
        let key = testKey(4).base64
        #expect(Redactor.redact("\(hex)/\(key)") == "(redacted)/(redacted)")
        // 65 digits are not a key.
        #expect(Redactor.redact("/k/\(hex)a/x") == "/k/\(hex)a/x")
    }

    @Test func redactsEscapedKeys() throws {
        let key = try #require(WGKey(rawValue: Data(repeating: 0xFB, count: 32))).base64
        #expect(key.contains("/") && key.contains("+"))
        let json = key.replacingOccurrences(of: "/", with: "\\/")
        #expect(Redactor.redact("{\"k\":\"\(json)\"}") == "{\"k\":\"(redacted)\"}")
        let percent = key.replacingOccurrences(of: "+", with: "%2B").replacingOccurrences(of: "/", with: "%2F")
            .replacingOccurrences(of: "=", with: "%3D")
        #expect(Redactor.redact("?key=\(percent)&x=1") == "?key=(redacted)&x=1")
        let plain = testKey(3).base64.replacingOccurrences(of: "=", with: "%3d")
        #expect(Redactor.redact("?key=\(plain)&x=1") == "?key=(redacted)&x=1")
    }

    @Test func redactsKeySplitInTwo() {
        let key = testKey(3).base64
        let head = String(key.prefix(20))
        let tail = String(key.dropFirst(20))
        #expect(Redactor.redact("PrivateKey = \(head)\n\(tail)\nnext") == "PrivateKey = (redacted)\nnext")
        #expect(Redactor.redact("\(head) \(tail)") == "(redacted)")
        #expect(Redactor.redact("\(head)\r\n  \(tail)") == "(redacted)")
        #expect(Redactor.redact("\"\(head)\\n\(tail)\"") == "\"(redacted)\"")
        // Known limit: three pieces are not reassembled.
        let three = "\(key.prefix(10)) \(key.dropFirst(10).prefix(10)) \(key.dropFirst(20))"
        #expect(Redactor.redact(three) == three)
    }

    @Test func keyWithExtraPaddingIsRedacted() {
        let key = testKey(3).base64
        #expect(Redactor.redact("k=\(key)=") == "k=(redacted)=")
        #expect(Redactor.redact("\(key)== x") == "(redacted)== x")
    }

    @Test func nonCanonicalPaddedKeyIsStillRedacted() {
        // "B=" at the end carries stray bits; WGKey(base64:) accepts it, so it must be hidden.
        let sloppy = String(repeating: "A", count: 42) + "B="
        #expect(WGKey(base64: sloppy) != nil)
        #expect(Redactor.redact("k \(sloppy)") == "k (redacted)")
    }

    @Test func leavesOtherTextAlone() {
        let untouched = [
            "", "hello world", "Address = 10.0.0.2/32", "a=b", "====",
            // 16 bytes.
            Data(count: 16).base64EncodedString(),
            // 33 bytes: 44 characters but no padding.
            Data(count: 33).base64EncodedString(),
            "naïve café ✓",
            // Paths and identifiers longer than a key, with no padding to anchor on.
            "/Applications/Example.app/Contents/Resources/LongResourceName",
            "/usr/local/lib/python3/site-packages/some_package/module_name",
            "com.apple.networkextension.packet-tunnel-provider-systemextension",
            "100%2Fdone", "a\\/b", "50%", "%3D%3D",
        ]
        for text in untouched {
            #expect(Redactor.redact(text) == text)
        }
    }

    @Test func redactedConfigHasNoKeys() {
        let config = TunnelConfig(
            name: "x",
            interface: InterfaceConfig(privateKey: testKey(1), addresses: [cidr("10.0.0.2/32")]),
            peers: [PeerConfig(publicKey: testKey(2), presharedKey: testKey(3),
                               endpoint: Endpoint(host: "vpn.example.com", port: 51820),
                               allowedIPs: [cidr("0.0.0.0/0")])])
        let text = config.redactedWgQuickText
        for seed: UInt8 in 1...3 {
            #expect(!text.contains(testKey(seed).base64))
        }
        #expect(text.contains("PrivateKey = (redacted)"))
        #expect(text.contains("PublicKey = (redacted)"))
        #expect(text.contains("PresharedKey = (redacted)"))
        #expect(text.contains("Endpoint = vpn.example.com:51820"))
        #expect(text.contains("Address = 10.0.0.2/32"))
    }
}
