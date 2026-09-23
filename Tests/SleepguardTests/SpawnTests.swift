// Author: Yaroslav Stanislavyk
import Darwin
import Foundation
import Testing

@testable import SleepguardCore

/// How `pmset` is run. Each test names the contract it protects.
@Suite struct SpawnTests {
    /// After the SIGKILL at the deadline: what `waitpid` returned, the wait status, and whether that
    /// is a timeout. A child that died on its own just before keeps its result. Our kill, a child
    /// still unreaped after the grace period (stuck in the kernel), or a failed wait is a timeout,
    /// never a success.
    static let afterKill: [(reaped: pid_t, status: Int32, timedOut: Bool)] = [
        (4242, 0x0000, false), (4242, 0x0300, false), (4242, 0x000F, false),
        (4242, 0x0009, true), (4242, 0x0089, true), (0, 0, true), (-1, 0, true),
    ]

    @Test func successfulCommandReportsExitCodeZero() async throws {
        let result = try await Spawn.run("/usr/bin/true", [], timeout: .seconds(5))
        #expect(result == SpawnResult(status: 0, output: ""))
    }

    @Test func nonZeroExitAndBothOutputStreamsAreCaptured() async throws {
        let result = try await Spawn.run("/bin/sh", ["-c", "echo hi; echo err >&2; exit 3"], timeout: .seconds(5))
        #expect(result.status == 3)
        #expect(result.output.contains("hi"))
        #expect(result.output.contains("err"))
    }

    @Test func commandThatOverrunsItsTimeoutIsKilled() async {
        let start = ContinuousClock.now
        await #expect(throws: SpawnError.timeout) {
            try await Spawn.run("/bin/sleep", ["5"], timeout: .milliseconds(200))
        }
        #expect(start.duration(to: .now) < .seconds(2))
    }

    /// Ctrl+C and a window close signal our process group; the restoring child must not be in it.
    @Test func childLeadsItsOwnProcessGroup() async throws {
        let result = try await Spawn.run("/bin/sh", ["-c", "echo \"$$ $(ps -o pgid= -p $$)\""], timeout: .seconds(5))
        let fields = result.output.split(whereSeparator: \.isWhitespace)
        #expect(fields.count == 2)
        #expect(fields.first == fields.last)
    }

    /// The child inherits the signals the guard ignores, so it cannot be killed mid-restore.
    @Test func ignoredSignalsStayIgnoredInTheChild() async throws {
        signal(SIGUSR1, SIG_IGN)
        defer { signal(SIGUSR1, SIG_DFL) }
        let result = try await Spawn.run("/bin/sh", ["-c", "kill -USR1 $$; echo survived"], timeout: .seconds(5))
        #expect(result == SpawnResult(status: 0, output: "survived\n"))
    }

    @Test func missingExecutableFailsToLaunch() async {
        await #expect(throws: SpawnError.launchFailed(errno: ENOENT)) {
            try await Spawn.run("/nonexistent/pmset", [], timeout: .seconds(5))
        }
    }

    /// Swift's cooperative threads block signals, and a child inherits the spawning thread's mask.
    /// A child must start with nothing blocked, whichever thread spawned it, and its death by
    /// signal N is reported as 128 + N. (SIGALRM: no test in this process ignores or handles it.)
    @Test func childStartsWithNoBlockedSignalsAndReportsDeathBySignal() async throws {
        let result = try await Spawn.run("/bin/sh", ["-c", "kill -ALRM $$; echo survived"], timeout: .seconds(5))
        #expect(result == SpawnResult(status: 142, output: ""))
    }

    /// The test hook's variables (and anything else from the caller) must never reach pmset.
    @Test func environmentContainsOnlyASystemPath() async throws {
        let result = try await Spawn.run("/usr/bin/env", [], timeout: .seconds(5))
        #expect(result.output == "PATH=/usr/bin:/bin:/usr/sbin:/sbin\n")
    }

    /// The child must not read from the guard's terminal.
    @Test func standardInputIsDevNull() async throws {
        let result = try await Spawn.run("/bin/cat", [], timeout: .seconds(5))
        #expect(result == SpawnResult(status: 0, output: ""))
    }

    /// A grandchild still holding the output pipe (the mock's kernel-lag writer) must not stall the restore.
    @Test func backgroundGrandchildDoesNotDelayTheResult() async throws {
        let start = ContinuousClock.now
        let result = try await Spawn.run("/bin/sh", ["-c", "sleep 3 & echo started"], timeout: .seconds(5))
        #expect(result.output == "started\n")
        #expect(start.duration(to: .now) < .milliseconds(2500), "the grandchild sleeps 3 s")
    }

    /// Output larger than a pipe buffer must be drained while waiting, or the child blocks forever.
    /// Only the first `outputLimit` bytes are kept. (No SIGPIPE in this pipeline: other suites
    /// ignore SIGPIPE process-wide, and children inherit that.)
    @Test func largeOutputDoesNotDeadlock() async throws {
        let command = "head -c 200000 /dev/zero | tr '\\0' x"
        let result = try await Spawn.run("/bin/sh", ["-c", command], timeout: .seconds(5))
        #expect(result.status == 0)
        #expect(result.output.utf8.count == Spawn.outputLimit)
    }

    /// A child that writes without a pause must not keep the wait loop from its deadline, and only
    /// the start of what it writes is kept. A regular file stands in for such a pipe: reading it
    /// never runs dry before its end.
    @Test func drainingIsBoundedPerCallAndInWhatItKeeps() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let path = scratch.path("output")
        let written = (0..<1_000_000).map { UInt8($0 % 251) }  // A pattern: the first bytes differ from the last.
        try Data(written).write(to: URL(fileURLWithPath: path))
        let descriptor = open(path, O_RDONLY)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        var bytes: [UInt8] = []
        let bound = Spawn.readsPerDrain * Spawn.chunkSize
        #expect(Spawn.drain(descriptor, into: &bytes) == bound)
        #expect(lseek(descriptor, 0, SEEK_CUR) == off_t(bound), "one call reads no further")
        while Spawn.drain(descriptor, into: &bytes) > 0 {}
        #expect(bytes == Array(written.prefix(Spawn.outputLimit)), "the first bytes are kept, not the last")
    }

    /// Setup calls are checked: a failure is a launch failure, never a silent fallback to defaults,
    /// which would lose the process group and the descriptor isolation.
    @Test func aFailingSetupCallIsALaunchFailure() {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        #expect(throws: SpawnError.launchFailed(errno: EBADF)) {
            try Spawn.checkSpawnCall(posix_spawn_file_actions_adddup2(&actions, -1, STDOUT_FILENO))
        }
        #expect(throws: SpawnError.launchFailed(errno: EBADF)) { try Spawn.checkSystemCall(fcntl(-1, F_GETFD)) }
    }

    @Test(arguments: SpawnTests.afterKill)
    func onlyAChildThatDiedOnItsOwnKeepsItsResult(_ row: (reaped: pid_t, status: Int32, timedOut: Bool)) {
        #expect(Spawn.isTimeout(reaped: row.reaped, pid: 4242, status: row.status) == row.timedOut)
    }
}
