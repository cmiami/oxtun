// swift-tools-version: 6.4
// Lets `swift test` run the tunnel logic against a fake engine, without Xcode
// or a signed system extension. The extension itself is built from project.yml.
//
// OXTUN_REAL_ENGINE=1 swift test   runs the opt-in tests against the real
// engine archive instead (Scripts/build-engine.sh first). The two cannot
// share a test bundle: both define the engine's C functions.
import PackageDescription

let repository = Context.packageDirectory + "/.."
let realEngine = Context.environment["OXTUN_REAL_ENGINE"] != nil
let engineHeaders = ["-Xcc", "-I\(repository)/engine/include"]

let tests: [Target] = realEngine
    ? [
        .testTarget(
            name: "RealEngineTests", dependencies: ["OxtunTunnelCore", "OxtunKit"], path: "Tests/RealEngineTests",
            swiftSettings: [.unsafeFlags(engineHeaders)],
            linkerSettings: [.unsafeFlags(["-L\(repository)/engine/target/lib-arm64", "-L\(repository)/engine/target/lib-x86_64", "-loxtun_engine"])]),
    ]
    : [
        .target(
            name: "FakeEngine", path: "Tests/FakeEngine",
            cSettings: [.unsafeFlags(["-I\(repository)/engine/include"])]),
        .testTarget(
            name: "TunnelTests", dependencies: ["OxtunTunnelCore", "FakeEngine", "OxtunKit"], path: "Tests/TunnelTests",
            swiftSettings: [.unsafeFlags(engineHeaders)]),
    ]

let package = Package(
    name: "OxtunTunnelTests",
    platforms: [.macOS("26.0")],
    dependencies: [.package(path: "../Packages/OxtunKit")],
    targets: [
        // Everything but main.swift. SwiftPM has no bridging-header setting,
        // so the header Xcode uses is passed to the compiler directly.
        .target(
            name: "OxtunTunnelCore", dependencies: ["OxtunKit"], path: ".",
            exclude: ["Tests", "main.swift"],
            swiftSettings: [.unsafeFlags(["-import-objc-header", "\(repository)/Config/Tunnel-Bridging-Header.h"] + engineHeaders)]),
    ] + tests
)
