// Author: Yaroslav Stanislavyk
@testable import SleepguardCore

extension StateFile {
    /// Acquires the lock, waiting out a transient hold. While any thread of this test process runs
    /// `posix_spawn`, the child briefly holds a copy of every open descriptor until its exec
    /// finishes, so a lock released a moment ago can still look held. Measured during
    /// implementation: 0 of 20,000 close-then-relock attempts refused with nothing else running,
    /// about 1% with four threads spawning. A genuinely leaked lock stays held and still fails once
    /// `timeout` has passed. It sleeps with `Task.sleep`, so it never blocks the main actor.
    static func acquireEventually(
        at path: String,
        timeout: Duration = .milliseconds(500)
    ) async throws -> StateAcquisition {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while true {
            do {
                return try acquire(at: path)
            } catch StateFileError.heldByOtherInstance where ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(2))
            }
        }
    }
}
