import Foundation
import OxtunKit

/// Failures surfaced to the system (and from there to the app) as NSError.
enum TunnelError: Error, Sendable, Equatable {
    case missingConfiguration
    case invalidConfiguration(String)
    case settingsRejected(String)
    case utunNotFound
    case engineStartFailed(String)
    case engineStopped
    case interfaceGone
    case storedOnly
    case storeFailed(String)
    case cancelled
    case notRunning

    /// The app recognises a store-only start by this domain and its code.
    static let domain = OxtunIdentifiers.extensionBundleID

    var code: Int {
        switch self {
        case .missingConfiguration: return 1
        case .invalidConfiguration: return 2
        case .settingsRejected: return 3
        case .utunNotFound: return 4
        case .engineStartFailed: return 5
        case .engineStopped: return 6
        case .interfaceGone: return 9
        case .storedOnly: return OxtunIdentifiers.storeOnlyCompletedErrorCode
        case .storeFailed: return OxtunIdentifiers.storeOnlyFailedErrorCode
        case .cancelled: return 7
        case .notRunning: return 8
        }
    }

    var message: String {
        switch self {
        case .missingConfiguration:
            return "This tunnel's configuration is not on this Mac yet. Open Oxtun and connect this tunnel once."
        case .invalidConfiguration(let detail):
            return "The WireGuard configuration is invalid: \(detail)"
        case .settingsRejected(let detail):
            return "macOS rejected the tunnel network settings: \(detail)"
        case .utunNotFound:
            return "The tunnel interface could not be located."
        case .engineStartFailed(let detail):
            return "The WireGuard engine failed to start: \(detail)"
        case .engineStopped:
            return "The WireGuard engine stopped unexpectedly."
        case .interfaceGone:
            return "The tunnel's network interface was closed by the system."
        case .storedOnly:
            return "The tunnel configuration was stored; no connection was requested."
        case .storeFailed(let detail):
            return "The tunnel configuration could not be stored: \(detail)"
        case .cancelled:
            return "The tunnel was stopped before it finished starting."
        case .notRunning:
            return "The tunnel is not running."
        }
    }

    var nsError: NSError {
        NSError(domain: Self.domain, code: code,
                userInfo: [NSLocalizedDescriptionKey: Redactor.redact(message)])
    }

    /// Any error as a readable NSError in our domain. Only the redacted
    /// description crosses: the system hands the error to the app.
    static func nsError(from error: any Error) -> NSError {
        if let error = error as? TunnelError { return error.nsError }
        return NSError(domain: domain, code: 100, userInfo: [
            NSLocalizedDescriptionKey: Redactor.redact(error.localizedDescription),
        ])
    }
}
