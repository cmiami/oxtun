import Testing
import OxtunKit
@testable import OxtunAppCore

@Suite struct TunnelNoticeTests {
    /// The notices a sequence of health reports leads to, each remembered the way the store does.
    private func notices(_ reports: [TunnelHealth]) -> [TunnelNotice] {
        var reportedStale = false
        return reports.compactMap { health in
            let notice = TunnelNotice.after(health, reportedStale: reportedStale)
            if let notice { reportedStale = notice == .stale }
            return notice
        }
    }

    @Test func aTunnelGoingStaleAndBackIsReportedOnceEach() {
        #expect(notices([.handshaking, .healthy, .stale, .stale, .healthy, .healthy]) == [.stale, .recovered])
    }

    @Test func connectingAndLosingTheNetworkAreNotNews() {
        #expect(notices([.handshaking, .healthy, .waitingForNetwork, .healthy, .waitingForNetwork, .handshaking]).isEmpty)
    }

    @Test func losingTheNetworkWhileStaleRepeatsNothing() {
        #expect(notices([.stale, .waitingForNetwork, .stale, .waitingForNetwork, .healthy]) == [.stale, .recovered])
    }
}
