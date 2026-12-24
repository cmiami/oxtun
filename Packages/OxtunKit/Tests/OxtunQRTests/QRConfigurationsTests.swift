import CoreImage
import Foundation
import Testing
import OxtunKit
import OxtunQR

private let conf = "[Interface]\nPrivateKey = \(WGKey.generatePrivate().base64)\nAddress = 10.0.0.2/32\n\n[Peer]\nPublicKey = \(WGKey.generatePrivate().publicKey.base64)\nEndpoint = vpn.example.com:51820\nAllowedIPs = 0.0.0.0/0, ::/0\n"

/// A PNG of the codes side by side on white.
private func png(_ texts: [String]) throws -> Data {
    var canvas = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 500 * max(1, texts.count), height: 500))
    for (index, text) in texts.enumerated() {
        let filter = try #require(CIFilter(name: "CIQRCodeGenerator", parameters: ["inputMessage": Data(text.utf8)]))
        let code = try #require(filter.outputImage).transformed(by: CGAffineTransform(scaleX: 5, y: 5))
        canvas = code.transformed(by: CGAffineTransform(translationX: CGFloat(500 * index + 50), y: 50)).composited(over: canvas)
    }
    return try #require(CIContext().pngRepresentation(of: canvas, format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB()))
}

@Suite struct QRConfigurationsTests {
    @Test func theTextComesBackAsItWasEncoded() throws {
        #expect(QRConfigurations.read(try png([conf])) == [conf])
    }

    @Test func codesForOtherThingsAreLeftOutAndRepeatsCountOnce() throws {
        #expect(QRConfigurations.read(try png(["https://example.com", conf, conf])) == [conf])
        #expect(QRConfigurations.read(try png(["https://example.com"])).isEmpty)
    }

    @Test func aBrokenConfigurationIsReturnedForTheImportCheckToRefuse() throws {
        let broken = "[Interface]\nPrivateKey = nonsense\n"
        #expect(QRConfigurations.read(try png([broken])) == [broken])
        #expect(!TunnelConfig.importCheck(wgQuick: broken, name: "Broken").canSave)
    }

    @Test func whatIsNotAnImageHoldsNothing() throws {
        #expect(QRConfigurations.read(Data(conf.utf8)).isEmpty)
        #expect(QRConfigurations.read(Data()).isEmpty)
        #expect(QRConfigurations.read(try png([])).isEmpty)
    }
}
