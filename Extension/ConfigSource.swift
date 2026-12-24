import Foundation
import OxtunKit

/// Finds the wg-quick text for a start. The text is secret: it is never logged.
enum ConfigSource {
    struct Loaded {
        var wgQuick: String
        /// A label for the parsed configuration only.
        var name: String
    }

    enum Outcome {
        case start(Loaded)
        /// The app only handed over a configuration or announced a deletion,
        /// and the store has it; no tunnel is to come up.
        case storedOnly
        case failed(TunnelError)
    }

    /// In order:
    ///  1. the provider configuration, for tunnels installed by an MDM profile
    ///     (its VendorConfig): the administrator's, so nothing the app passes
    ///     replaces it and nothing is stored for it;
    ///  2. the start options, when the app starts the tunnel (and the text is
    ///     then stored for later option-less starts);
    ///  3. the copy stored by an earlier start, for on-demand and
    ///     system-initiated starts.
    ///
    /// Copies of tunnels missing from the app's listing, if the options have one, are deleted last.
    static func load(options: [String: Any]?, providerConfiguration: [String: Any]?, serverAddress: String?,
                     store: ConfigStore?, events: EventLog) -> Outcome {
        let storeOnly = options?[OxtunIdentifiers.startOptionStoreOnlyKey] as? Bool == true
        let idString = providerConfiguration?[OxtunIdentifiers.providerConfigTunnelIDKey] as? String
        let tunnelID = idString.flatMap { UUID(uuidString: $0) }
        let name = tunnelName(tunnelID: idString, serverAddress: serverAddress)
        defer { prune(listing: options?[OxtunIdentifiers.startOptionListingKey], keeping: tunnelID, store: store) }

        if let text = text(providerConfiguration?[OxtunIdentifiers.wgQuickConfigKey]) {
            if storeOnly { return .failed(.storeFailed("this tunnel is installed by a profile")) }
            Log.provider.info("configuration taken from the managed VPN configuration")
            return .start(Loaded(wgQuick: text, name: name))
        }

        let supplied = text(options?[OxtunIdentifiers.wgQuickConfigKey])
        if storeOnly {
            // The app's handover counts on this: anything short of done is a failure.
            guard let tunnelID, let store else { return .failed(.storeFailed("no tunnel id or no store")) }
            do {
                try update(store, tunnelID: tunnelID, wgQuick: supplied)
            } catch {
                return .failed(.storeFailed(error.localizedDescription))
            }
            return .storedOnly
        }
        if let supplied {
            Log.provider.info("configuration supplied by the app")
            if let tunnelID, let store {
                do {
                    try store.save(supplied, tunnelID: tunnelID)
                } catch {
                    // The tunnel still comes up; only later on-demand starts miss the copy.
                    events.record(.warning, "Could not store the tunnel configuration for on-demand starts: \(error.localizedDescription)")
                }
            } else {
                Log.provider.warning("configuration not stored: no tunnel id or no store")
            }
            return .start(Loaded(wgQuick: supplied, name: name))
        }
        if let tunnelID, let text = store?.load(tunnelID: tunnelID) {
            Log.provider.info("configuration taken from the stored copy")
            return .start(Loaded(wgQuick: text, name: name))
        }
        return .failed(.missingConfiguration)
    }

    /// The app's update of the store while a tunnel is connected (a
    /// store-only start is impossible then), for any of its tunnels.
    static func store(tunnelID: String, wgQuick: String?, store: ConfigStore?) -> ProviderResponse {
        guard let store else { return .failure("The configuration store is unavailable.") }
        guard let id = UUID(uuidString: tunnelID) else { return .failure("The tunnel identifier is not valid.") }
        do {
            try update(store, tunnelID: id, wgQuick: wgQuick)
            return .ok
        } catch {
            return .failure("Could not store the tunnel configuration: \(error.localizedDescription)")
        }
    }

    /// The app's listing, sent while a tunnel is connected: copies of tunnels not in it are deleted.
    static func prune(_ listing: TunnelListing, store: ConfigStore?) -> ProviderResponse {
        guard let store else { return .failure("The configuration store is unavailable.") }
        do {
            let deleted = try store.prune(keeping: listing.tunnelIDs, writtenBefore: listing.listedAt)
            if deleted > 0 { Log.provider.info("\(deleted, privacy: .public) stored configurations of removed tunnels deleted") }
            return .ok
        } catch {
            return .failure("Could not delete stored tunnel configurations: \(error.localizedDescription)")
        }
    }

    /// The listing in a start's options. No listing, or one that cannot be read, deletes nothing;
    /// a failure is only logged, since the start does not depend on it and the next listing tries again.
    private static func prune(listing option: Any?, keeping tunnelID: UUID?, store: ConfigStore?) {
        guard let option else { return }
        guard let data = option as? Data, var listing = try? WireCodec.decode(TunnelListing.self, from: data) else {
            Log.provider.warning("tunnel listing unreadable; no stored configuration deleted")
            return
        }
        if let tunnelID { listing.tunnelIDs.insert(tunnelID) }
        if case .failure(let message) = prune(listing, store: store) { Log.provider.errorRedacted(message) }
    }

    /// Saves `wgQuick` as the copy for `tunnelID`, or deletes that copy when there is no text.
    private static func update(_ store: ConfigStore, tunnelID: UUID, wgQuick: String?) throws {
        if let wgQuick {
            try store.save(wgQuick, tunnelID: tunnelID)
            Log.provider.info("configuration stored")
        } else {
            try store.erase(tunnelID: tunnelID)
            Log.provider.info("stored configuration deleted")
        }
    }

    /// The app passes a String; a profile's VendorConfig may deliver a String or UTF-8 Data.
    private static func text(_ value: Any?) -> String? {
        let text: String?
        if let string = value as? String {
            text = string
        } else if let data = value as? Data {
            text = String(data: data, encoding: .utf8)
        } else {
            text = nil
        }
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    /// The provider cannot see the configuration's display name, and a
    /// profile-installed tunnel has no tunnel id, so fall back to the server
    /// address the profile (or app) set.
    private static func tunnelName(tunnelID: String?, serverAddress: String?) -> String {
        for candidate in [tunnelID, serverAddress] {
            if let name = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty { return name }
        }
        return "tunnel"
    }
}
