import Foundation
import OxtunKit
import Testing
@testable import OxtunTunnelCore

/// The configuration store and the three ways a configuration reaches it.
/// Every test works in its own temporary directory.
@Suite struct ConfigStoreTests {
    private final class Scratch {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("oxtun-tests-\(UUID().uuidString)/TunnelConfigs")
        lazy var store = ConfigStore(directory: directory)
        let events = EventLog()

        deinit {
            try? FileManager.default.removeItem(at: directory.deletingLastPathComponent())
        }

        var files: [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
        }

        func mode(_ path: String) throws -> Int {
            let attributes = try FileManager.default.attributesOfItem(atPath: path)
            return try #require(attributes[.posixPermissions] as? Int)
        }

        func load(options: [String: Any]?, tunnel: UUID?, managed: Any? = nil, serverAddress: String? = nil) -> ConfigSource.Outcome {
            var provider: [String: Any] = [:]
            provider["TunnelID"] = tunnel?.uuidString
            provider["WgQuickConfig"] = managed
            return ConfigSource.load(options: options, providerConfiguration: provider, serverAddress: serverAddress,
                                     store: store, events: events)
        }
    }

    private func text(_ outcome: ConfigSource.Outcome) -> String? {
        if case .start(let loaded) = outcome { return loaded.wgQuick }
        return nil
    }

    private func name(_ outcome: ConfigSource.Outcome) -> String? {
        if case .start(let loaded) = outcome { return loaded.name }
        return nil
    }

    private func isStoredOnly(_ outcome: ConfigSource.Outcome) -> Bool {
        if case .storedOnly = outcome { return true }
        return false
    }

    private func failure(_ outcome: ConfigSource.Outcome) -> TunnelError? {
        if case .failed(let error) = outcome { return error }
        return nil
    }

    private func isMissing(_ outcome: ConfigSource.Outcome) -> Bool {
        failure(outcome) == .missingConfiguration
    }

    // MARK: Starts

    @Test func optionsAreStoredRootOnlyForLaterStarts() throws {
        let scratch = Scratch()
        let tunnel = UUID()
        #expect(text(scratch.load(options: ["WgQuickConfig": "TEXT-1" as NSString], tunnel: tunnel)) == "TEXT-1")
        #expect(try scratch.mode(scratch.directory.path) == 0o700)
        #expect(try scratch.mode(scratch.directory.appendingPathComponent("\(tunnel.uuidString).conf").path) == 0o600)

        // An on-demand start carries no options.
        #expect(text(scratch.load(options: nil, tunnel: tunnel)) == "TEXT-1")
        // A later start replaces the copy; the option may arrive as data.
        #expect(text(scratch.load(options: ["WgQuickConfig": Data("TEXT-2".utf8) as NSData], tunnel: tunnel)) == "TEXT-2")
        #expect(text(scratch.load(options: nil, tunnel: tunnel)) == "TEXT-2")
        #expect(scratch.files.count == 1)
    }

    @Test func aSaveClearsTemporariesLeftByAnInterruptedOne() {
        let scratch = Scratch()
        let tunnel = UUID()
        _ = scratch.load(options: ["WgQuickConfig": "FIRST" as NSString], tunnel: tunnel)
        FileManager.default.createFile(atPath: scratch.directory.appendingPathComponent(".stale.tmp").path, contents: Data())
        _ = scratch.load(options: ["WgQuickConfig": "SECOND" as NSString], tunnel: tunnel)
        #expect(scratch.files == ["\(tunnel.uuidString).conf"])
    }

    @Test func managedConfigurationIsUsedButNotStored() {
        let scratch = Scratch()
        let string = scratch.load(options: nil, tunnel: nil, managed: "MDM-TEXT", serverAddress: "vpn.example.com")
        #expect(text(string) == "MDM-TEXT")
        #expect(name(string) == "vpn.example.com")
        let data = scratch.load(options: nil, tunnel: nil, managed: Data("MDM-DATA".utf8))
        #expect(text(data) == "MDM-DATA")
        #expect(name(data) == "tunnel")
        #expect(scratch.files.isEmpty)
    }

    @Test func startOptionsNeverReplaceAManagedConfiguration() {
        let scratch = Scratch()
        let tunnel = UUID()
        let outcome = scratch.load(options: ["WgQuickConfig": "APP" as NSString], tunnel: tunnel, managed: "MDM")
        #expect(text(outcome) == "MDM")
        #expect(scratch.files.isEmpty)
    }

    @Test func nothingToStartFrom() {
        let scratch = Scratch()
        #expect(isMissing(scratch.load(options: nil, tunnel: UUID())))
        #expect(isMissing(scratch.load(options: ["WgQuickConfig": "  \n" as NSString], tunnel: UUID())))
        #expect(TunnelError.missingConfiguration.nsError.localizedDescription
            == "This tunnel's configuration is not on this Mac yet. Open Oxtun and connect this tunnel once.")
    }

    @Test func aTunnelIDCannotNameAPathOutsideTheStore() {
        let scratch = Scratch()
        let outcome = ConfigSource.load(
            options: ["WgQuickConfig": "TEXT" as NSString], providerConfiguration: ["TunnelID": "../../etc/x"],
            serverAddress: nil, store: scratch.store, events: scratch.events)
        #expect(text(outcome) == "TEXT")
        #expect(scratch.files.isEmpty)
    }

    // MARK: Store-only starts

    @Test func storeOnlyStoresAndStartsNothing() {
        let scratch = Scratch()
        let tunnel = UUID()
        let outcome = scratch.load(options: ["WgQuickConfig": "TEXT" as NSString, "StoreOnly": true as NSNumber], tunnel: tunnel)
        #expect(isStoredOnly(outcome))
        #expect(scratch.store.load(tunnelID: tunnel) == "TEXT")
    }

    @Test func storeOnlyWithoutTextDeletesThisTunnelsCopyOnly() {
        let scratch = Scratch()
        let kept = UUID(), deleted = UUID()
        _ = scratch.load(options: ["WgQuickConfig": "KEPT" as NSString, "StoreOnly": true as NSNumber], tunnel: kept)
        _ = scratch.load(options: ["WgQuickConfig": "DELETED" as NSString, "StoreOnly": true as NSNumber], tunnel: deleted)

        #expect(isStoredOnly(scratch.load(options: ["StoreOnly": true as NSNumber], tunnel: deleted)))
        #expect(scratch.files == ["\(kept.uuidString).conf"])
        // Deleting what is already gone is done too.
        #expect(isStoredOnly(scratch.load(options: ["StoreOnly": true as NSNumber], tunnel: deleted)))
        #expect(isMissing(scratch.load(options: nil, tunnel: deleted)))
    }

    @Test func storeOnlyNeverFallsThroughToAStart() {
        let scratch = Scratch()
        let tunnel = UUID()
        _ = scratch.load(options: ["WgQuickConfig": "STORED" as NSString], tunnel: tunnel)
        // A stored copy and a managed configuration are both there to start from.
        #expect(isStoredOnly(scratch.load(options: ["WgQuickConfig": "NEW" as NSString, "StoreOnly": true as NSNumber],
                                          tunnel: tunnel)))
        #expect(failure(scratch.load(options: ["StoreOnly": true as NSNumber], tunnel: tunnel, managed: "MDM"))
            == .storeFailed("this tunnel is installed by a profile"))
        #expect(text(scratch.load(options: ["StoreOnly": false as NSNumber], tunnel: tunnel)) == "NEW")
    }

    @Test func storeOnlyThatCannotStoreFails() throws {
        let scratch = Scratch()
        let options: [String: Any] = ["WgQuickConfig": "TEXT" as NSString, "StoreOnly": true as NSNumber]
        #expect(failure(scratch.load(options: options, tunnel: nil)) == .storeFailed("no tunnel id or no store"))
        let noStore = ConfigSource.load(options: options, providerConfiguration: ["TunnelID": UUID().uuidString],
                                        serverAddress: nil, store: nil, events: scratch.events)
        #expect(failure(noStore) == .storeFailed("no tunnel id or no store"))

        // Unwritable: the store's directory is a file.
        try FileManager.default.createDirectory(at: scratch.directory.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: scratch.directory.path, contents: Data())
        let outcome = scratch.load(options: options, tunnel: UUID())
        #expect(TunnelError.nsError(from: try #require(failure(outcome))).code == 11)
        // A real start still comes up, with a warning.
        #expect(text(scratch.load(options: ["WgQuickConfig": "TEXT" as NSString], tunnel: UUID())) == "TEXT")
        #expect(scratch.events.events().map(\.kind) == [.warning])
    }

    // MARK: The app's listing

    private func option(_ listing: TunnelListing) throws -> NSData {
        try WireCodec.encode(listing) as NSData
    }

    /// Dates a stored copy as if it had been written `seconds` ago.
    private func age(_ tunnel: UUID, by seconds: TimeInterval, in scratch: Scratch) throws {
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -seconds)],
            ofItemAtPath: scratch.directory.appendingPathComponent("\(tunnel.uuidString).conf").path)
    }

    @Test func aStartDeletesTheCopiesOfTunnelsNotListed() throws {
        let scratch = Scratch()
        let started = UUID(), listed = UUID(), removed = UUID()
        for tunnel in [started, listed, removed] {
            try scratch.store.save("OLD", tunnelID: tunnel)
            try age(tunnel, by: 60, in: scratch)
        }
        FileManager.default.createFile(atPath: scratch.directory.appendingPathComponent(".stale.tmp").path, contents: Data())
        let listing = try option(TunnelListing(tunnelIDs: [started, listed], listedAt: Date()))
        #expect(text(scratch.load(options: ["WgQuickConfig": "NEW" as NSString, "TunnelListing": listing], tunnel: started)) == "NEW")
        #expect(scratch.files == [started, listed].map { "\($0.uuidString).conf" }.sorted())
        #expect(scratch.store.load(tunnelID: started) == "NEW")
    }

    @Test func aStartKeepsItsOwnCopyEvenIfNotListed() throws {
        let scratch = Scratch()
        let started = UUID()
        try scratch.store.save("STORED", tunnelID: started)
        let listing = try option(TunnelListing(tunnelIDs: [], listedAt: Date(timeIntervalSinceNow: 60)))
        #expect(text(scratch.load(options: ["TunnelListing": listing], tunnel: started)) == "STORED")
        #expect(scratch.store.load(tunnelID: started) == "STORED")
    }

    @Test func storeOnlyStartsDeleteThemToo() throws {
        let scratch = Scratch()
        let saved = UUID(), removed = UUID()
        try scratch.store.save("REMOVED", tunnelID: removed)
        try age(removed, by: 60, in: scratch)
        // The listing is from before `saved` was created; its own start still keeps it.
        let listing = try option(TunnelListing(tunnelIDs: [], listedAt: Date(timeIntervalSinceNow: -30)))
        #expect(isStoredOnly(scratch.load(
            options: ["WgQuickConfig": "SAVED" as NSString, "StoreOnly": true as NSNumber, "TunnelListing": listing], tunnel: saved)))
        #expect(scratch.files == ["\(saved.uuidString).conf"])
    }

    @Test func aCopyWrittenAfterTheListingIsKept() throws {
        let scratch = Scratch()
        let created = UUID(), removed = UUID()
        try scratch.store.save("CREATED", tunnelID: created)
        try scratch.store.save("REMOVED", tunnelID: removed)
        try age(removed, by: 60, in: scratch)
        // Listed before `created` had a configuration, delivered after its copy.
        let listing = TunnelListing(tunnelIDs: [], listedAt: Date(timeIntervalSinceNow: -30))
        #expect(ConfigSource.prune(listing, store: scratch.store) == .ok)
        #expect(scratch.files == ["\(created.uuidString).conf"])
        // A later listing without it means it is gone.
        #expect(ConfigSource.prune(TunnelListing(tunnelIDs: [], listedAt: Date(timeIntervalSinceNow: 1)), store: scratch.store) == .ok)
        #expect(scratch.files.isEmpty)
    }

    @Test func withoutAReadableListingNothingIsDeleted() throws {
        let scratch = Scratch()
        let other = UUID(), started = UUID()
        for tunnel in [other, started] {
            try scratch.store.save("KEPT", tunnelID: tunnel)
            try age(tunnel, by: 60, in: scratch)
        }
        #expect(text(scratch.load(options: nil, tunnel: started)) == "KEPT")
        let broken = Data(#"{"listedAt":9999999999,"tunnelIDs":["x"]}"#.utf8) as NSData
        #expect(text(scratch.load(options: ["TunnelListing": broken], tunnel: started)) == "KEPT")
        #expect(scratch.files.count == 2)
    }

    @Test func aCopyThatCannotBeDeletedIsReported() throws {
        let scratch = Scratch()
        #expect(ConfigSource.prune(TunnelListing(tunnelIDs: [], listedAt: Date()), store: scratch.store) == .ok)
        let stuck = UUID(), removed = UUID()
        // unlink refuses a directory.
        try FileManager.default.createDirectory(
            at: scratch.directory.appendingPathComponent("\(stuck.uuidString).conf"), withIntermediateDirectories: true)
        try scratch.store.save("REMOVED", tunnelID: removed)
        guard case .failure = ConfigSource.prune(TunnelListing(tunnelIDs: [], listedAt: Date(timeIntervalSinceNow: 1)), store: scratch.store)
        else { return #expect(Bool(false), "the failure was not reported") }
        // The rest is deleted all the same.
        #expect(scratch.files == ["\(stuck.uuidString).conf"])
    }

    // MARK: The store message, used while a tunnel is connected

    @Test func messageStoresAndDeletesOneTunnelsCopy() throws {
        let scratch = Scratch()
        let running = UUID(), other = UUID()
        try scratch.store.save("RUNNING", tunnelID: running)

        #expect(ConfigSource.store(tunnelID: other.uuidString, wgQuick: "OTHER", store: scratch.store) == .ok)
        #expect(scratch.store.load(tunnelID: other) == "OTHER")
        #expect(ConfigSource.store(tunnelID: other.uuidString, wgQuick: nil, store: scratch.store) == .ok)
        #expect(scratch.files == ["\(running.uuidString).conf"])
    }

    @Test func messageFailuresChangeNothing() throws {
        let scratch = Scratch()
        let existing = UUID()
        try scratch.store.save("EXISTING", tunnelID: existing)

        #expect(ConfigSource.store(tunnelID: "../x", wgQuick: "TEXT", store: scratch.store)
            == .failure("The tunnel identifier is not valid."))
        #expect(scratch.files == ["\(existing.uuidString).conf"])
        #expect(ConfigSource.store(tunnelID: existing.uuidString, wgQuick: nil, store: nil)
            == .failure("The configuration store is unavailable."))
    }
}
