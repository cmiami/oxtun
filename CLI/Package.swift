// swift-tools-version: 6.4
import PackageDescription

let kit: Target.Dependency = .product(name: "OxtunKit", package: "OxtunKit")
let qr: Target.Dependency = .product(name: "OxtunQR", package: "OxtunKit")

let package = Package(
    name: "OxtunCLI",
    platforms: [.macOS("26.0")],
    products: [
        // Transport, client and server core. Linked by the app (for App/Control) and the CLI.
        .library(name: "OxtunControl", targets: ["OxtunControl"]),
        // Everything the tool does, as a library so tests can drive it in-process.
        .library(name: "OxtunCLI", targets: ["OxtunCLI"]),
        .executable(name: "oxtun", targets: ["oxtun"]),
    ],
    dependencies: [
        .package(path: "../Packages/OxtunKit"),
    ],
    targets: [
        .target(name: "OxtunControl", dependencies: [kit], path: "Shared"),
        .target(name: "OxtunCLI", dependencies: ["OxtunControl", kit, qr], path: "Sources/OxtunCLI"),
        .executableTarget(name: "oxtun", dependencies: ["OxtunCLI"], path: ".",
                          exclude: ["Shared", "Sources", "Tests"], sources: ["main.swift"]),
        .testTarget(name: "OxtunCLITests", dependencies: ["OxtunCLI", "OxtunControl", "oxtun", kit],
                    path: "Tests/OxtunCLITests"),
    ]
)
