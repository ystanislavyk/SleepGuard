// Author: Yaroslav Stanislavyk
import Darwin
import Foundation
import Testing

@testable import SleepguardCore

extension StateAcquisition {
    var lock: StateLock {
        switch self {
        case .fresh(let lock), .stale(let lock, _): lock
        }
    }

    var staleRecord: StateRecord? {
        switch self {
        case .fresh: nil
        case .stale(_, let record): record
        }
    }
}

/// The flock-guarded state file that refuses a second instance and lets the
/// next start recover the true original value after an unclean death. The file is never deleted,
/// so every instance always locks the same file.
final class StateFileTests {
    let scratch: Scratch
    let path: String

    init() throws {
        scratch = try Scratch()
        path = scratch.path("sleepguard.state")
    }

    deinit { scratch.remove() }

    func contents(of file: String? = nil) -> String? { try? String(contentsOfFile: file ?? path, encoding: .utf8) }

    @Test func missingFileIsAcquiredFreshAndCreatedEmpty() throws {
        let acquisition = try StateFile.acquire(at: path)
        defer { acquisition.lock.release(clearing: true) }
        #expect(acquisition.staleRecord == nil)
        #expect(contents() == "")
    }

    @Test func writeStoresTheRecordAsText() throws {
        let lock = try StateFile.acquire(at: path).lock
        defer { lock.release(clearing: true) }
        try lock.write(StateRecord(pid: 123, original: false))
        #expect(contents() == "pid=123\noriginal=0\n")
        try lock.write(StateRecord(pid: 456, original: true))
        #expect(contents() == "pid=456\noriginal=1\n")
    }

    /// The rewrite goes over the old bytes and then trims, so a shorter record leaves no tail.
    @Test func shorterRecordReplacesALongerOneExactly() throws {
        let lock = try StateFile.acquire(at: path).lock
        defer { lock.release(clearing: true) }
        try lock.write(StateRecord(pid: 1_234_567, original: true))
        try lock.write(StateRecord(pid: 42, original: false))
        #expect(contents() == "pid=42\noriginal=0\n")
    }

    @Test func secondAcquireWhileHeldIsRefusedAndNamesTheHolder() throws {
        let lock = try StateFile.acquire(at: path).lock
        defer { lock.release(clearing: true) }
        try lock.write(StateRecord(pid: 123, original: false))
        #expect(throws: StateFileError.heldByOtherInstance(pid: 123)) { try StateFile.acquire(at: self.path) }
        #expect(contents() == "pid=123\noriginal=0\n")
    }

    /// Clearing empties the file in place: it is never unlinked, so no instance can end up
    /// holding a lock on a deleted file while another creates a new one.
    @Test func clearingEmptiesTheFileInPlaceAndFreesTheLock() async throws {
        let lock = try StateFile.acquire(at: path).lock
        try lock.write(StateRecord(pid: 123, original: false))
        lock.release(clearing: true)
        #expect(contents() == "")
        let again = try await StateFile.acquireEventually(at: path)
        defer { again.lock.release(clearing: true) }
        #expect(again.staleRecord == nil)
    }

    @Test func recordLeftByADeadOwnerIsStale() throws {
        try "pid=999\noriginal=0\n".write(toFile: path, atomically: false, encoding: .utf8)
        let acquisition = try StateFile.acquire(at: path)
        defer { acquisition.lock.release(clearing: true) }
        #expect(acquisition.staleRecord == StateRecord(pid: 999, original: false))
    }

    @Test func releaseWithoutClearingKeepsTheRecordForTheNextStart() async throws {
        let lock = try StateFile.acquire(at: path).lock
        try lock.write(StateRecord(pid: 123, original: true))
        lock.release(clearing: false)
        let next = try await StateFile.acquireEventually(at: path)
        defer { next.lock.release(clearing: true) }
        #expect(next.staleRecord == StateRecord(pid: 123, original: true))
    }

    @Test func corruptContentIsRefusedAndLeftUntouched() throws {
        try "garbage".write(toFile: path, atomically: false, encoding: .utf8)
        #expect(throws: StateFileError.corrupt(path: path)) { try StateFile.acquire(at: self.path) }
        #expect(contents() == "garbage")
    }

    /// O_NOFOLLOW: a planted symlink must be neither followed nor allowed to create its target.
    @Test func symlinkAtThePathIsRefusedWithoutTouchingItsTarget() throws {
        let target = scratch.path("planted-target")
        #expect(symlink(target, path) == 0)
        #expect(throws: StateFileError.io(operation: "open", errno: ELOOP)) { try StateFile.acquire(at: self.path) }
        #expect(!FileManager.default.fileExists(atPath: target))
    }

    @Test func releasingTwiceIsHarmless() async throws {
        let lock = try StateFile.acquire(at: path).lock
        lock.release(clearing: true)
        lock.release(clearing: true)
        let again = try await StateFile.acquireEventually(at: path)
        defer { again.lock.release(clearing: true) }
        #expect(again.staleRecord == nil)
    }

    /// A lock dropped without an explicit release is still freed, keeping its record.
    @Test func droppedLockIsFreedAndKeepsItsRecord() async throws {
        do {
            let lock = try StateFile.acquire(at: path).lock
            try lock.write(StateRecord(pid: 123, original: false))
        }
        let next = try await StateFile.acquireEventually(at: path)
        defer { next.lock.release(clearing: true) }
        #expect(next.staleRecord == StateRecord(pid: 123, original: false))
    }

    /// A child spawned without close-on-exec defaults inherits every descriptor lacking FD_CLOEXEC.
    /// The lock's descriptor has it (O_CLOEXEC), so the child must not keep the lock: otherwise the
    /// next start sees "already running" for as long as the child lives (5 s here).
    @Test func lockDoesNotLeakIntoChildProcesses() async throws {
        let lock = try StateFile.acquire(at: path).lock
        try lock.write(StateRecord(pid: 123, original: false))
        let child = try InheritingChild(command: "echo ready; exec /bin/sleep 5")
        defer { child.stop() }
        #expect(child.readLine() == "ready")
        lock.release(clearing: false)
        let next = try await StateFile.acquireEventually(at: path)
        defer { next.lock.release(clearing: true) }
        #expect(next.staleRecord == StateRecord(pid: 123, original: false))
    }

    @Test(
        arguments: [
            ("pid=5\noriginal=1\n", StateRecord(pid: 5, original: true)),
            ("original=0\npid=7", StateRecord(pid: 7, original: false)),
            ("pid=5\noriginal=1\nnote=later\n", StateRecord(pid: 5, original: true)),
            ("pid=5\noriginal=2\n", nil),
            ("pid=x\noriginal=1\n", nil),
            ("pid=0\noriginal=1\n", nil),
            ("pid=-5\noriginal=1\n", nil),
            ("pid=5\n", nil),
            ("", nil),
        ] as [(String, StateRecord?)])
    func parseAcceptsOnlyCompleteValidRecords(_ row: (text: String, record: StateRecord?)) {
        #expect(StateFile.parse(row.text) == row.record)
    }
}

/// A child launched with plain `posix_spawn`: unlike Foundation's `Process`, it inherits every open
/// descriptor that is not marked close-on-exec.
private final class InheritingChild {
    let pid: pid_t
    private let output: Int32

    init(command: String) throws {
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { throw HarnessError.spawnFailed(errno) }
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, ends[1], STDOUT_FILENO)
        posix_spawn_file_actions_addclose(&actions, ends[0])
        let words: [String] = ["/bin/sh", "-c", command]
        let arguments: [UnsafeMutablePointer<CChar>?] = words.map { strdup($0) } + [nil]
        defer { for pointer in arguments { free(pointer) } }
        let environment: [UnsafeMutablePointer<CChar>?] = [strdup("PATH=/usr/bin:/bin"), nil]
        defer { for pointer in environment { free(pointer) } }
        var spawned: pid_t = 0
        let result = posix_spawn(&spawned, "/bin/sh", &actions, nil, arguments, environment)
        close(ends[1])
        guard result == 0 else {
            close(ends[0])
            throw HarnessError.spawnFailed(result)
        }
        pid = spawned
        output = ends[0]
    }

    /// Blocks until the child prints a line.
    func readLine() -> String {
        var bytes: [UInt8] = []
        var byte: UInt8 = 0
        while read(output, &byte, 1) == 1, byte != UInt8(ascii: "\n") { bytes.append(byte) }
        return String(decoding: bytes, as: UTF8.self)
    }

    func stop() {
        kill(pid, SIGKILL)
        var status: Int32 = 0
        waitpid(pid, &status, 0)
        close(output)
    }
}
