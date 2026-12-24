// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "OxtunKit",
    platforms: [.macOS("26.0")],
    products: [
        .library(name: "OxtunKit", targets: ["OxtunKit"]),
        // Configurations from QR codes. Apart from OxtunKit, so only what uses it links Vision.
        .library(name: "OxtunQR", targets: ["OxtunQR"]),
    ],
    targets: [
        .target(name: "OxtunKit"),
        .target(name: "OxtunQR"),
        .testTarget(name: "OxtunKitTests", dependencies: ["OxtunKit"]),
        .testTarget(name: "OxtunQRTests", dependencies: ["OxtunKit", "OxtunQR"]),
    ]
)
