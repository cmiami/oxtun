import Foundation
import os
import OxtunKit

/// Bounded ring of timeline events, served to the app by `ProviderRequest.events`.
///
/// One per provider: the system extension process hosts every tunnel, and a
/// tunnel's app must never be handed another tunnel's endpoints or history.
/// Ids start at 1 with each provider.
final class EventLog: Sendable {
    /// As many as a diagnostics report shows.
    static let capacity = 200

    private static let maxMessageLength = 300

    private struct State {
        var nextID: UInt64 = 1
        var events: [TunnelEvent] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    @discardableResult
    func record(_ kind: TunnelEvent.Kind, _ message: String) -> TunnelEvent {
        let safe = String(Redactor.redact(message).prefix(Self.maxMessageLength))
        let event = state.withLock { state -> TunnelEvent in
            let event = TunnelEvent(id: state.nextID, date: Date(), kind: kind, message: safe)
            state.nextID += 1
            state.events.append(event)
            if state.events.count > Self.capacity {
                state.events.removeFirst(state.events.count - Self.capacity)
            }
            return event
        }
        // Messages name hosts and addresses: private in the system log.
        switch kind {
        case .error:
            Log.events.error("\(kind.rawValue, privacy: .public): \(safe, privacy: .private)")
        case .warning:
            Log.events.warning("\(kind.rawValue, privacy: .public): \(safe, privacy: .private)")
        default:
            Log.events.info("\(kind.rawValue, privacy: .public): \(safe, privacy: .private)")
        }
        return event
    }

    /// The events held, oldest first.
    func events() -> [TunnelEvent] {
        state.withLock { $0.events }
    }
}
