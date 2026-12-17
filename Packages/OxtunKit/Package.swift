// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "OxtunKit",
    platforms: [.macOS("26.0")],
    products: [
        .library(name: "OxtunKit", targets: ["OxtunKit"]),
    ],
    targets: [
        .target(name: "OxtunKit"),
        .testTarget(name: "OxtunKitTests", dependencies: ["OxtunKit"]),
    ]
)
