import Foundation
import OxtunKit

/// Has the running extension drop the copies of tunnels that no longer exist, then forgets what
/// the app itself still keeps for them.
enum RemovedTunnelSweep {
    /// `stored` are the tunnels with a Keychain item. `mayForget` is asked after the extension has
    /// answered, because a save may have begun meanwhile. Unless the extension confirms, nothing is
    /// forgotten and the next sweep tries again.
    @MainActor
    static func run(listing: TunnelListing, stored: [UUID],
                    send: (ProviderRequest) async throws -> ProviderResponse,
                    mayForget: (UUID) -> Bool, forget: (UUID) -> Void) async {
        guard (try? await send(.prune(listing))) == .ok else { return }
        for id in stored where !listing.tunnelIDs.contains(id) && mayForget(id) { forget(id) }
    }
}
