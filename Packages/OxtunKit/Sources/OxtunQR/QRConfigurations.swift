import CoreGraphics
import Foundation
import ImageIO
import Vision

/// Reads WireGuard configurations out of pictures of QR codes. The code holds the wg-quick text itself.
/// A target of its own, so the tunnel extension does not load Vision.
public enum QRConfigurations {
    /// The largest image file worth reading: well above any screenshot or photo.
    public static let maximumImageBytes = 50_000_000
    /// Longest side an image is decoded at, which bounds the memory a crafted file can ask for.
    private static let maximumPixels = 4096

    /// The configurations in an image file's data; empty if it is not an image or shows none.
    public static func read(_ data: Data) -> [String] {
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                       kCGImageSourceThumbnailMaxPixelSize: maximumPixels] as [CFString: Any]
        guard data.count <= maximumImageBytes, let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return [] }
        return read(image)
    }

    /// The text of every QR code in the image that is meant as a configuration, each once. Whether it is
    /// a valid one is for the import check to say, as for a file.
    public static func read(_ image: CGImage) -> [String] {
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        try? VNImageRequestHandler(cgImage: image).perform([request])
        var found: [String] = []
        for text in (request.results ?? []).compactMap(\.payloadStringValue)
        where text.localizedCaseInsensitiveContains("[Interface]") && !found.contains(text) {
            found.append(text)
        }
        return found
    }
}
