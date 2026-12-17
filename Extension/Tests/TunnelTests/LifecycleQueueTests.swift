import os
import Testing
@testable import OxtunTunnelCore

@Suite struct LifecycleQueueTests {
    @Test func jobsRunOneAtATimeInOrder() async {
        let queue = LifecycleQueue()
        let seen = OSAllocatedUnfairLock(initialState: [Int]())
        for job in 0..<200 {
            queue.enqueue {
                // Some jobs suspend; the next must still wait for them.
                if job % 7 == 0 { await Task.yield() }
                seen.withLock { $0.append(job) }
            }
        }
        await withCheckedContinuation { drained in
            queue.enqueue { drained.resume() }
        }
        #expect(seen.withLock { $0 } == Array(0..<200))
    }
}
