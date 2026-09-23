// Author: Yaroslav Stanislavyk
import Darwin

/// The outcome of a finished child process.
public struct SpawnResult: Sendable, Equatable {
    /// The exit code, or 128 + N when the child was killed by signal N.
    public let status: Int32
    /// Standard output and standard error, interleaved as written.
    public let output: String

    public init(status: Int32, output: String) {
        self.status = status
        self.output = output
    }
}

public enum SpawnError: Error, Equatable, Sendable {
    case launchFailed(errno: Int32)
    case timeout
}

/// Runs a command the way the guard needs `pmset` run.
public enum Spawn {
    static let environment = ["PATH=/usr/bin:/bin:/usr/sbin:/sbin"]
    static let pollInterval: Duration = .milliseconds(10)
    /// Reads per `drain` call, so a child that writes without pause cannot keep the wait loop from
    /// its deadline.
    static let readsPerDrain = 8
    static let chunkSize = 16_384
    /// Output kept for error messages. The log shows 200 characters of it; the rest is read and
    /// dropped, so the child never blocks on a full pipe.
    static let outputLimit = 65_536
    /// How long a child killed at the deadline gets to be reaped. One stuck in the kernel may not
    /// die for a long time, and the caller must never hang on it.
    static let killGrace: Duration = .seconds(1)

    /// - The child leads its own process group, so terminal signals sent to the guard's group
    ///   (Ctrl+C, window close) never reach it.
    /// - It inherits the guard's ignored signals: there is deliberately no `POSIX_SPAWN_SETSIGDEF`.
    ///   It starts with no blocked signals, whichever thread spawned it.
    /// - It gets only stdin = `/dev/null` and stdout + stderr = one pipe (`POSIX_SPAWN_CLOEXEC_DEFAULT`),
    ///   so it can inherit neither the terminal nor the state file's lock.
    /// - Every setup call is checked: a failure is a launch failure, never a silent fallback to
    ///   defaults that would lose the process group or the descriptor isolation.
    /// - Output is drained while waiting, a bounded amount per turn, and EOF is never awaited, so
    ///   neither a chatty child nor a grandchild that keeps the pipe open can stall the caller.
    /// - The timeout counts awake time. At the deadline the group is killed and reaped for at most
    ///   `killGrace`; a child that had exited on its own just before keeps its result.
    public static func run(_ path: String, _ arguments: [String], timeout: Duration) async throws -> SpawnResult {
        var ends: [Int32] = [-1, -1]
        try checkSystemCall(pipe(&ends))
        let (readEnd, writeEnd) = (ends[0], ends[1])
        defer { close(readEnd) }
        let launched = Result {
            try checkSystemCall(fcntl(readEnd, F_SETFD, FD_CLOEXEC))
            try checkSystemCall(fcntl(writeEnd, F_SETFD, FD_CLOEXEC))
            let flags = try checkSystemCall(fcntl(readEnd, F_GETFL))
            try checkSystemCall(fcntl(readEnd, F_SETFL, flags | O_NONBLOCK))
            return try launch(path, arguments, output: writeEnd)
        }
        close(writeEnd)
        let pid = try launched.get()

        var bytes: [UInt8] = []
        var status: Int32 = 0
        // Awake time: a system sleep during the wait must not use the timeout up.
        let clock = SuspendingClock()
        let deadline = clock.now.advanced(by: timeout)
        while true {
            drain(readEnd, into: &bytes)
            let reaped = waitpid(pid, &status, WNOHANG)
            if reaped == pid { break }
            if reaped == -1 {
                let error = errno
                if error != EINTR { throw SpawnError.launchFailed(errno: error) }
            }
            if clock.now >= deadline {
                if killpg(pid, SIGKILL) != 0 { kill(pid, SIGKILL) }
                let reapedAfterKill = await reapAfterKill(pid, status: &status)
                if isTimeout(reaped: reapedAfterKill, pid: pid, status: status) { throw SpawnError.timeout }
                break  // It exited on its own just before the kill: that result stands.
            }
            await pause()
        }
        drain(readEnd, into: &bytes)
        return SpawnResult(status: exitStatus(status), output: String(decoding: bytes, as: UTF8.self))
    }

    /// Decodes a `wait(2)` status: the exit code, or 128 + N when the child was killed by signal N.
    static func exitStatus(_ status: Int32) -> Int32 {
        let signal = status & 0x7f
        return signal == 0 ? (status >> 8) & 0xff : 128 + signal
    }

    /// After the SIGKILL at the deadline: a timeout, unless `waitpid` reaped the child and it had
    /// exited on its own just before, in which case that result stands. Our kill, a child still
    /// unreaped after `killGrace`, or a failed wait is a timeout, never a success.
    static func isTimeout(reaped: pid_t, pid: pid_t, status: Int32) -> Bool {
        reaped != pid || status & 0x7f == SIGKILL
    }

    /// A `posix_spawn*` setup call, which returns 0 or an error number.
    static func checkSpawnCall(_ result: Int32) throws {
        guard result == 0 else { throw SpawnError.launchFailed(errno: result) }
    }

    /// A call that returns -1 and sets `errno` when it fails.
    @discardableResult
    static func checkSystemCall(_ result: Int32) throws -> Int32 {
        guard result != -1 else { throw SpawnError.launchFailed(errno: errno) }
        return result
    }

    /// Reads what the pipe holds now, at most `readsPerDrain` chunks per call. Keeps the first
    /// `outputLimit` bytes and drops the rest, which still empties the pipe. Returns the bytes read.
    @discardableResult
    static func drain(_ descriptor: Int32, into bytes: inout [UInt8]) -> Int {
        var total = 0
        var reads = 0
        var chunk = [UInt8](repeating: 0, count: chunkSize)
        while reads < readsPerDrain {
            let count = read(descriptor, &chunk, chunk.count)
            if count > 0 {
                reads += 1
                total += count
                let room = outputLimit - bytes.count
                if room > 0 { bytes.append(contentsOf: chunk[..<min(count, room)]) }
            } else if count == -1 && errno == EINTR {
                continue
            } else {
                break  // 0 is EOF; -1 with EAGAIN means nothing more for now.
            }
        }
        return total
    }

    private static func launch(_ path: String, _ arguments: [String], output: Int32) throws -> pid_t {
        var attributes: posix_spawnattr_t?
        try checkSpawnCall(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        let flags = POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT
        try checkSpawnCall(posix_spawnattr_setflags(&attributes, Int16(flags)))
        try checkSpawnCall(posix_spawnattr_setpgroup(&attributes, 0))
        // Nothing blocked: cooperative-pool threads block signals, and a child inherits the spawning
        // thread's mask. The protection comes from the ignored dispositions and the separate group.
        var nothingBlocked = sigset_t()
        sigemptyset(&nothingBlocked)
        try checkSpawnCall(posix_spawnattr_setsigmask(&attributes, &nothingBlocked))

        var actions: posix_spawn_file_actions_t?
        try checkSpawnCall(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        try checkSpawnCall(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0))
        try checkSpawnCall(posix_spawn_file_actions_adddup2(&actions, output, STDOUT_FILENO))
        try checkSpawnCall(posix_spawn_file_actions_adddup2(&actions, output, STDERR_FILENO))

        let argv = CStrings([path] + arguments)
        let envp = CStrings(environment)
        var pid: pid_t = 0
        try checkSpawnCall(posix_spawn(&pid, path, &actions, &attributes, argv.pointers, envp.pointers))
        return pid
    }

    /// Reaps a child killed at the deadline, waiting at most `killGrace`. Returns what `waitpid`
    /// returned last: the pid once reaped, 0 while the child is still there, -1 after an error.
    private static func reapAfterKill(_ pid: pid_t, status: inout Int32) async -> pid_t {
        let giveUp = ContinuousClock.now.advanced(by: killGrace)
        while true {
            let reaped = waitpid(pid, &status, WNOHANG)
            if reaped == pid { return pid }
            if reaped == -1 && errno != EINTR { return -1 }
            if ContinuousClock.now >= giveUp { return 0 }
            await pause()
        }
    }

    /// Sleeps one poll interval. If the task is cancelled it still waits, so the loop never spins.
    private static func pause() async {
        do { try await Task.sleep(for: pollInterval) } catch { usleep(10_000) }
    }
}

/// NUL-terminated copies of Swift strings for argv/envp, freed with their owner.
private final class CStrings {
    let pointers: [UnsafeMutablePointer<CChar>?]

    init(_ strings: [String]) {
        pointers = strings.map { strdup($0) } + [nil]
    }

    deinit {
        for pointer in pointers { free(pointer) }
    }
}
