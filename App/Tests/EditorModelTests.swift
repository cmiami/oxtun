import Testing
import OxtunKit
@testable import OxtunAppCore

@MainActor
@Suite struct EditorModelTests {
    private let key = WGKey.generatePrivate()

    private func editor(_ peer: String) -> EditorModel {
        let text = "[Interface]\nPrivateKey = \(key.base64)\nAddress = 10.0.0.2/32\n\n[Peer]\nPublicKey = \(key.publicKey.base64)\n" + peer
        return EditorModel(request: EditorRequest(tunnelID: nil, name: "Office", wgQuick: text, preferences: TunnelPreferences()))
    }

    private func allowedIPs(_ editor: EditorModel) throws -> [String] {
        try TunnelConfig(wgQuick: editor.currentText, name: "Office").peers.flatMap(\.allowedIPs).map(\.description)
    }

    @Test func aCommentWithAUnicodeLineBreakStaysAComment() throws {
        let editor = editor("# note\u{2028}AllowedIPs = 0.0.0.0/0\nAllowedIPs = 10.0.0.0/8\n")
        #expect(try allowedIPs(editor) == ["10.0.0.0/8"])
        editor.peers[0].keepalive = "25"
        #expect(try allowedIPs(editor) == ["10.0.0.0/8"])
    }

    @Test func anUnchangedFormSavesTheTextAsWritten() {
        let editor = editor("AllowedIPs = 10.0.0.0/8 # office\n")
        editor.name = "Renamed"
        #expect(editor.currentText.hasSuffix("AllowedIPs = 10.0.0.0/8 # office\n"))
    }

    @Test func aSectionHeaderWithACommentStartsAPeer() {
        let editor = editor("AllowedIPs = 10.0.0.0/8\n\n[Peer] # home\nPublicKey = \(key.publicKey.base64)\nAllowedIPs = 192.168.0.0/16\n")
        #expect(editor.peers.map(\.allowedIPs) == [["10.0.0.0/8"], ["192.168.0.0/16"]])
    }

    @Test func listsSplitWhereTheParserSplitsThem() {
        #expect(editor("AllowedIPs = 10.0.0.0/8 192.168.0.0/16,fd00::/8\n").peers[0].allowedIPs == ["10.0.0.0/8", "192.168.0.0/16", "fd00::/8"])
    }

    @Test func syntaxErrorsLandOnTheirField() {
        let editor = editor("AllowedIPs = 10.0.0.0/8\n")
        editor.peers[0].keepalive = "never"
        #expect(editor.validate(localNetworks: [], conflict: nil).errors[.peer(1, "persistentkeepalive")] != nil)
    }

    @Test func theRoutingChoiceKeepsListedSubnets() {
        let editor = editor("AllowedIPs = 0.0.0.0/0, ::/0, 10.0.0.0/8\n")
        let peer = editor.peers[0].id
        #expect(editor.peers[0].routesEverything)
        editor.setRoutesEverything(false, for: peer)
        #expect(editor.peers[0].allowedIPs == ["10.0.0.0/8"])
        editor.setRoutesEverything(true, for: peer)
        #expect(editor.peers[0].allowedIPs == ["0.0.0.0/0", "::/0", "10.0.0.0/8"])
    }

    @Test func blockingAFullTunnelNeedsADNSServer() {
        let full = editor("AllowedIPs = 0.0.0.0/0, ::/0\n")
        #expect(full.blockingNeedsDNS)
        full.dns = ["corp.example"]
        #expect(full.blockingNeedsDNS)
        full.dns = ["10.0.0.1"]
        #expect(!full.blockingNeedsDNS)
        #expect(!editor("AllowedIPs = 10.0.0.0/8\n").blockingNeedsDNS)
    }

    @Test func theEditorJudgesBlockingAsTheBackendDoes() {
        #expect(editor("AllowedIPs = 0.0.0.0/0\n").blocksAllNetworks)
        #expect(editor("AllowedIPs = 0.0.0.0/1, 128.0.0.0/1\n").blocksAllNetworks)
        #expect(!editor("AllowedIPs = 10.0.0.0/8\n").blocksAllNetworks)
        let unfinished = editor("AllowedIPs = 0.0.0.0/0, ::/0\n")
        unfinished.privateKey = ""
        #expect(unfinished.blocksAllNetworks)
    }

    @Test func aDefaultRouteForOneFamilyIsNotAllTraffic() {
        #expect(!editor("AllowedIPs = 0.0.0.0/0\n").peers[0].routesEverything)
    }
}
