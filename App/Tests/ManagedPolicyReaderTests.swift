import Foundation
import Testing
import OxtunKit
@testable import OxtunAppCore

private struct FixedSource: ManagedPreferenceSource {
    var values: [String: ForcedPreference]
    func forcedValue(forKey key: String) -> ForcedPreference { values[key] ?? .notForced }
}

private func policy(_ values: [String: ForcedPreference]) -> ManagedPolicy {
    ManagedPolicyReader.policy(from: FixedSource(values: values))
}

@Suite struct ManagedPolicyReaderTests {
    @Test func nothingForcedIsStandalone() {
        #expect(policy([:]) == .standalone)
    }

    @Test func managedForced() {
        #expect(policy([ManagedPolicyKey.managed: .bool(true)]) == ManagedPolicy(isManaged: true, allowUserToggle: true, allowUpdates: true))
    }

    @Test func managedWithToggleOff() {
        #expect(policy([ManagedPolicyKey.managed: .bool(true), ManagedPolicyKey.allowUserToggle: .bool(false)])
            == ManagedPolicy(isManaged: true, allowUserToggle: false, allowUpdates: true))
    }

    @Test func managedForcedFalseIsStandalone() {
        #expect(policy([ManagedPolicyKey.managed: .bool(false), ManagedPolicyKey.allowUserToggle: .bool(false)]) == .standalone)
    }

    @Test func toggleOffWithoutManagedIsStandalone() {
        #expect(policy([ManagedPolicyKey.allowUserToggle: .bool(false)]) == .standalone)
    }

    @Test func nonBooleanManagedIsManaged() {
        #expect(policy([ManagedPolicyKey.managed: .invalid]).isManaged)
    }

    @Test func nonBooleanToggleRemovesTheToggle() {
        #expect(policy([ManagedPolicyKey.managed: .bool(true), ManagedPolicyKey.allowUserToggle: .invalid])
            == ManagedPolicy(isManaged: true, allowUserToggle: false, allowUpdates: true))
    }

    @Test func standaloneUpdatesItself() {
        #expect(policy([:]).allowUpdates)
        // Without Managed the key means nothing, like the others.
        #expect(policy([ManagedPolicyKey.allowUpdates: .bool(false)]) == .standalone)
    }

    @Test func managedUpdatesItselfUnlessForbidden() {
        #expect(policy([ManagedPolicyKey.managed: .bool(true)]).allowUpdates)
        #expect(policy([ManagedPolicyKey.managed: .bool(true), ManagedPolicyKey.allowUpdates: .bool(true)]).allowUpdates)
        #expect(!policy([ManagedPolicyKey.managed: .bool(true), ManagedPolicyKey.allowUpdates: .bool(false)]).allowUpdates)
    }

    @Test func nonBooleanAllowUpdatesTurnsUpdatesOff() {
        #expect(!policy([ManagedPolicyKey.managed: .bool(true), ManagedPolicyKey.allowUpdates: .invalid]).allowUpdates)
    }

    @Test func blockingIsRequiredWithOrWithoutManagement() {
        #expect(!policy([:]).requiresBlocking)
        #expect(!policy([ManagedPolicyKey.blockOutsideTunnel: .bool(false)]).requiresBlocking)
        let alone = policy([ManagedPolicyKey.blockOutsideTunnel: .bool(true)])
        #expect(alone == ManagedPolicy(isManaged: false, allowUserToggle: true, allowUpdates: true, requiresBlocking: true))
        #expect(policy([ManagedPolicyKey.blockOutsideTunnel: .invalid]).requiresBlocking)
        #expect(policy([ManagedPolicyKey.managed: .bool(true), ManagedPolicyKey.blockOutsideTunnel: .bool(true)]).requiresBlocking)
    }

    // Neither a value the user wrote nor a launch argument is forced, so the real source reports nothing.
    @Test func userWrittenValueIsIgnored() {
        let domain = "oxtun.policytest.\(UUID().uuidString)"
        CFPreferencesSetAppValue(ManagedPolicyKey.managed as CFString, kCFBooleanTrue, domain as CFString)
        CFPreferencesAppSynchronize(domain as CFString)
        defer {
            CFPreferencesSetAppValue(ManagedPolicyKey.managed as CFString, nil, domain as CFString)
            CFPreferencesAppSynchronize(domain as CFString)
        }
        let source = ManagedPreferencesSource(applicationID: domain)
        #expect(source.forcedValue(forKey: ManagedPolicyKey.managed) == .notForced)
        #expect(ManagedPolicyReader.policy(from: source) == .standalone)
    }
}
