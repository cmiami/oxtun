// swift-tools-version: 6.4
// Lets `swift test` run the store, editor, policy, masking and update-rule tests without Xcode.
// The app itself is built from project.yml.
import PackageDescription

let package = Package(
    name: "OxtunAppTests",
    platforms: [.macOS("26.0")],
    dependencies: [.package(path: "../Packages/OxtunKit")],
    targets: [
        .target(name: "OxtunAppCore", dependencies: ["OxtunKit"], path: ".", exclude: ["Tests"], sources: [
            "Store/PeerStatus.swift", "Store/RemovedTunnelSweep.swift", "Store/Tunnel.swift", "Store/TunnelBackend.swift", "Store/TunnelStore.swift", "Store/TunnelStore+Control.swift", "Store/TunnelRules.swift",
            "System/AddressMask.swift", "System/Diagnostics.swift", "System/DisplayFormat.swift", "System/IssueText.swift", "System/LocalNetworks.swift",
            "System/ManagedPolicyReader.swift", "System/RouteTable.swift", "System/TunnelNotice.swift", "System/UpdateRules.swift",
            "Views/Editor/EditorModel.swift",
        ]),
        .testTarget(name: "OxtunAppCoreTests", dependencies: ["OxtunAppCore", "OxtunKit"], path: "Tests"),
    ]
)
