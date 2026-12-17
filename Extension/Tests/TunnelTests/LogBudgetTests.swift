import Testing
@testable import OxtunTunnelCore

@Suite struct LogBudgetTests {
    @Test func aFloodIsCappedPerWindowAndTheDropsAreReported() {
        var budget = LogBudget()
        let second = LogBudget.window
        var emitted = 0
        for line in 0..<5000 where budget.admit(now: second + UInt64(line)).emit {
            emitted += 1
        }
        #expect(emitted == LogBudget.linesPerWindow)

        // The first line of the next window carries the count of what was lost.
        let next = budget.admit(now: 2 * second)
        #expect(next.emit)
        #expect(next.droppedBefore == 5000 - LogBudget.linesPerWindow)
        #expect(budget.admit(now: 2 * second + 1).droppedBefore == 0)
    }
}
