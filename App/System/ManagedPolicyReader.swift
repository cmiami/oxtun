import Foundation
import OxtunKit

/// One policy key as an administrator's profile set it.
enum ForcedPreference: Equatable {
    /// No profile sets the key.
    case notForced
    case bool(Bool)
    /// A profile sets the key to something that is not a Boolean.
    case invalid
}

/// Where policy values come from. Only values forced by a configuration
/// profile count; nothing the user can write or pass at launch is consulted.
protocol ManagedPreferenceSource {
    func forcedValue(forKey key: String) -> ForcedPreference
}

/// The managed preferences layer of the app's own domain.
struct ManagedPreferencesSource: ManagedPreferenceSource {
    var applicationID: String = OxtunIdentifiers.appBundleID

    // CFPreferences rather than UserDefaults: UserDefaults answers from launch arguments first.
    func forcedValue(forKey key: String) -> ForcedPreference {
        let id = applicationID as CFString
        // Picks up a profile installed or removed since the last read.
        CFPreferencesAppSynchronize(id)
        guard CFPreferencesAppValueIsForced(key as CFString, id) else { return .notForced }
        guard let value = CFPreferencesCopyAppValue(key as CFString, id), CFGetTypeID(value) == CFBooleanGetTypeID() else { return .invalid }
        return .bool(CFBooleanGetValue((value as! CFBoolean)))
    }
}

enum ManagedPolicyReader {
    /// A forced key that cannot be read as a Boolean takes its restrictive meaning.
    static func policy(from source: any ManagedPreferenceSource) -> ManagedPolicy {
        // Read with or without management: it is about the tunnels users create themselves.
        let requiresBlocking = switch source.forcedValue(forKey: ManagedPolicyKey.blockOutsideTunnel) {
        case .notForced, .bool(false): false
        case .bool(true), .invalid: true
        }
        switch source.forcedValue(forKey: ManagedPolicyKey.managed) {
        case .notForced, .bool(false):
            var policy = ManagedPolicy.standalone
            policy.requiresBlocking = requiresBlocking
            return policy
        case .bool(true), .invalid: break
        }
        let allowUserToggle = switch source.forcedValue(forKey: ManagedPolicyKey.allowUserToggle) {
        case .notForced, .bool(true): true
        case .bool(false), .invalid: false
        }
        let allowUpdates = switch source.forcedValue(forKey: ManagedPolicyKey.allowUpdates) {
        case .notForced, .bool(true): true
        case .bool(false), .invalid: false
        }
        return ManagedPolicy(isManaged: true, allowUserToggle: allowUserToggle, allowUpdates: allowUpdates, requiresBlocking: requiresBlocking)
    }
}
