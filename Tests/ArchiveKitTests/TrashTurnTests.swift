import Foundation
import Testing
@testable import ArchiveKit

/// macOS refuses one of two first moves to the Trash made at the same moment. These check the turns, not the real Trash.
struct TrashTurnTests {
    @Test func movesNeverOverlap() {
        let inside = NSLock()
        nonisolated(unsafe) var overlaps = 0
        DispatchQueue.concurrentPerform(iterations: 16) { _ in
            Disposal.takingTurns {
                guard inside.try() else { overlaps += 1; return }
                usleep(1_000)
                inside.unlock()
            }
        }
        #expect(overlaps == 0)
    }

    /// PictureKit locks `FileManager.default` too: a move here waits for one there.
    @Test func aMoveWaitsForAnotherKitsMove() {
        let order = NSLock()
        nonisolated(unsafe) var events: [String] = []
        @Sendable func note(_ event: String) { order.withLock { events.append(event) } }
        let started = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
        objc_sync_enter(FileManager.default)
        Thread.detachNewThread {
            started.signal()
            Disposal.takingTurns { note("ours") }
            done.signal()
        }
        started.wait()
        usleep(50_000)
        note("theirs")
        objc_sync_exit(FileManager.default)
        done.wait()
        #expect(events == ["theirs", "ours"])
    }

    @Test func aMoveThatFailsGivesItsTurnBack() {
        struct Refused: Error {}
        #expect(throws: Refused.self) { try Disposal.takingTurns { throw Refused() } }
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread { Disposal.takingTurns { _ = done.signal() } }
        #expect(done.wait(timeout: .now() + 5) == .success)
    }
}
