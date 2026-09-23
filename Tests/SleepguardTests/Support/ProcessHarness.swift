// Author: Yaroslav Stanislavyk
import Darwin
import Foundation

@testable import SleepguardCore

enum HarnessError: Error, CustomStringConvertible {
    case notBuilt(String)
    case spawnFailed(Int32)
    case timedOut(String)

    var description: String {
        switch self {
        case .notBuilt(let detail): "sleepguard binary not found near \(detail)"
        case .spawnFailed(let code): "posix_spawn failed: \(String(cString: strerror(code)))"
        case .timedOut(let detail): "timed out: \(detail)"
        }
    }
}

/// How a run ended. An exit status and death by a signal can look the same as a number (a shell
/// shows death by signal N as 128+N), so tests assert the case, not just the code.
enum Termination: Equatable, CustomStringConvertible {
    case exited(Int32)
    case signaled(Int32)

    init(waitStatus raw: Int32) {
        let signal = raw & 0x7f
        self = signal == 0 ? .exited((raw >> 8) & 0xff) : .signaled(signal)
    }

    var description: String {
        switch self {
        case .exited(let code): "exited(\(code))"
        case .signaled(let number): "killed by signal \(number)"
        }
    }
}

/// Where SwiftPM put the built products: next to the test image. Found through the dynamic
/// loader, because Swift Testing loads no `.xctest` bundle into `Bundle.allBundles`.
func productsDirectory(containing executable: String) throws -> URL {
    var info = Dl_info()
    guard dladdr(#dsohandle, &info) != 0, let name = info.dli_fname else { throw HarnessError.notBuilt("?") }
    let image = String(cString: name)
    var directory = URL(fileURLWithPath: image).deletingLastPathComponent()
    for _ in 0..<6 {
        if FileManager.default.isExecutableFile(atPath: directory.appendingPathComponent(executable).path) {
            return directory
        }
        directory = directory.deletingLastPathComponent()
    }
    throw HarnessError.notBuilt(image)
}

/// One run of the built `sleepguard` binary, started the way a shell starts it: in
/// its own process group, with default signal dispositions and an empty signal mask, and the test
/// hook pointing it at a scratch directory of fixture files and the mock `pmset`.
final class SleepguardRun {
    let scratch: Scratch
    let interval: Double
    let owl: Bool
    /// Each run writes its own output file, so two runs can share one directory.
    let outputName: String
    private let ownsScratch: Bool
    private(set) var pid: pid_t = 0
    private var termination: Termination?
    private var pipeRead: Int32 = -1
    private var pipeBytes: [UInt8] = []

    init(
        battery: String? = "80 charging",
        kernel: String? = "0",
        saved: String? = "0",
        lid: String? = "open",
        interval: Double = 1,
        owl: Bool = false
    ) throws {
        scratch = try Scratch()
        ownsScratch = true
        outputName = "output.log"
        self.interval = interval
        self.owl = owl
        if let battery { try write("battery", battery) }
        if let kernel { try write("flag-kernel", kernel) }
        if let saved { try write("flag-saved", saved) }
        if let lid { try write("lid", lid) }
        try MockPMSet.install(in: scratch.url.path)
    }

    /// A second run against the same directory, state file and mock: a second instance.
    /// It never removes the directory it does not own.
    init(sharingDirectoryOf other: SleepguardRun, interval: Double = 1) {
        scratch = other.scratch
        ownsScratch = false
        outputName = "output-second.log"
        self.interval = interval
        owl = false
    }

    deinit {
        if pid > 0 && termination == nil {
            killpg(pid, SIGKILL)
            var raw: Int32 = 0
            waitpid(pid, &raw, 0)
        }
        if pipeRead >= 0 { close(pipeRead) }
        if ownsScratch { scratch.remove() }
    }

    func path(_ name: String) -> String { scratch.path(name) }

    func write(_ name: String, _ content: String) throws {
        try content.write(toFile: path(name), atomically: true, encoding: .utf8)
    }

    /// A fixture or mock file, without surrounding whitespace.
    func file(_ name: String) -> String? {
        (try? String(contentsOfFile: path(name), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var output: String { (try? String(contentsOfFile: path(outputName), encoding: .utf8)) ?? "" }

    /// Standard error, when the run was started with `separateStderr`.
    var stderrOutput: String { (try? String(contentsOfFile: path("stderr.log"), encoding: .utf8)) ?? "" }

    var calls: [String] {
        guard let text = try? String(contentsOfFile: path("calls.log"), encoding: .utf8) else { return [] }
        return text.split(separator: "\n").map(String.init)
    }

    var stateFileExists: Bool { FileManager.default.fileExists(atPath: path("sleepguard.state")) }

    /// Whether the state file holds a record. A cleared state file is empty.
    var hasRecord: Bool { !(file("sleepguard.state") ?? "").isEmpty }

    var diagnostics: String {
        drainPipe()
        return """
            --- \(outputName) ---
            \(output)
            --- stdout pipe ---
            \(String(decoding: pipeBytes, as: UTF8.self))
            --- calls.log ---
            \(calls.joined(separator: "\n"))
            """
    }

    /// - `terminal`: stdout and stderr are the pseudo-terminal's device, and the output is read from
    ///   its master side, like a pipe's.
    /// - `closedOutput`: the guard starts with descriptors 1 and 2 closed.
    /// - `ignoringSIGCHLD`: a shell sets SIGCHLD to ignored and execs the guard, which inherits it.
    func start(
        testHook: Bool = true,
        stdoutPipe: Bool = false,
        separateStderr: Bool = false,
        terminal: PseudoTerminal? = nil,
        closedOutput: Bool = false,
        ignoringSIGCHLD: Bool = false
    ) throws {
        let binary = try productsDirectory(containing: "sleepguard").appendingPathComponent("sleepguard").path
        let arguments = ignoringSIGCHLD ? ["/bin/sh", "-c", "trap '' CHLD; exec \"$0\"", binary] : [binary]
        var environment = ["PATH=/usr/bin:/bin:/usr/sbin:/sbin"]
        if testHook {
            environment += ["SLEEPGUARD_TEST_DIR=\(scratch.url.path)", "SLEEPGUARD_TEST_INTERVAL=\(interval)"]
            if owl { environment.append("SLEEPGUARD_TEST_OWL=1") }
        }

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        let flags = POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT
        posix_spawnattr_setflags(&attributes, Int16(flags))
        posix_spawnattr_setpgroup(&attributes, 0)
        var everything = sigset_t()
        sigfillset(&everything)
        posix_spawnattr_setsigdefault(&attributes, &everything)
        var nothing = sigset_t()
        sigemptyset(&nothing)
        posix_spawnattr_setsigmask(&attributes, &nothing)

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        let logFlags = O_WRONLY | O_CREAT | O_TRUNC
        var pipeWrite: Int32 = -1
        if stdoutPipe {
            var ends: [Int32] = [-1, -1]
            guard pipe(&ends) == 0 else { throw HarnessError.spawnFailed(errno) }
            (pipeRead, pipeWrite) = (ends[0], ends[1])
            _ = fcntl(pipeRead, F_SETFD, FD_CLOEXEC)
            _ = fcntl(pipeWrite, F_SETFD, FD_CLOEXEC)
            _ = fcntl(pipeRead, F_SETFL, fcntl(pipeRead, F_GETFL) | O_NONBLOCK)
            posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, path(outputName), logFlags, 0o644)
            posix_spawn_file_actions_adddup2(&actions, pipeWrite, STDOUT_FILENO)
        } else if separateStderr {
            posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, path(outputName), logFlags, 0o644)
            posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, path("stderr.log"), logFlags, 0o644)
        } else if let terminal {
            posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, terminal.slavePath, O_WRONLY | O_NOCTTY, 0)
            posix_spawn_file_actions_adddup2(&actions, STDOUT_FILENO, STDERR_FILENO)
            pipeRead = fcntl(terminal.master, F_DUPFD_CLOEXEC, 0)  // Shares the master's O_NONBLOCK.
        } else if !closedOutput {
            posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, path(outputName), logFlags, 0o644)
            posix_spawn_file_actions_adddup2(&actions, STDERR_FILENO, STDOUT_FILENO)
        }
        // With `closedOutput` nothing is set up: POSIX_SPAWN_CLOEXEC_DEFAULT leaves 1 and 2 closed.

        var spawned: pid_t = 0
        let result = withCStrings(arguments) { argv in
            withCStrings(environment) { envp in
                posix_spawn(&spawned, arguments[0], &actions, &attributes, argv, envp)
            }
        }
        if pipeWrite >= 0 { close(pipeWrite) }
        guard result == 0 else { throw HarnessError.spawnFailed(result) }
        pid = spawned
    }

    /// Waits until the file `name` holds `value` (without surrounding whitespace).
    func waitForFile(_ name: String, toHold value: String, timeout: Duration = .seconds(5)) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while file(name) != value {
            guard ContinuousClock.now < deadline else {
                throw HarnessError.timedOut("\(name) never held \"\(value)\"\n\(diagnostics)")
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Waits until the output (file or pipe) contains `needle`.
    func waitForOutput(_ needle: String, timeout: Duration = .seconds(5)) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while true {
            drainPipe()
            if (output + String(decoding: pipeBytes, as: UTF8.self)).contains(needle) { return }
            guard ContinuousClock.now < deadline else {
                throw HarnessError.timedOut("\"\(needle)\" never appeared\n\(diagnostics)")
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Waits until the mock `pmset` has logged `call` (it logs before acting on it).
    func waitForCall(_ call: String, timeout: Duration = .seconds(5)) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !calls.contains(call) {
            guard ContinuousClock.now < deadline else {
                throw HarnessError.timedOut("pmset call \"\(call)\" never came\n\(diagnostics)")
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Like `kill <pid>`: only the guard itself. A no-op before `start`: pid 0 would mean our own group.
    func signal(_ number: Int32) {
        guard pid > 0 else { return }
        kill(pid, number)
    }

    /// Like Ctrl+C or a closing window: the whole foreground process group.
    func signalGroup(_ number: Int32) {
        guard pid > 0 else { return }
        killpg(pid, number)
    }

    func waitForExit(timeout: Duration = .seconds(10)) async throws -> Termination {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while true {
            if !isRunning, let termination { return termination }
            guard ContinuousClock.now < deadline else {
                throw HarnessError.timedOut("no exit within \(timeout)\n\(diagnostics)")
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    var isRunning: Bool {
        guard pid > 0, termination == nil else { return false }
        var raw: Int32 = 0
        if waitpid(pid, &raw, WNOHANG) == pid {
            termination = Termination(waitStatus: raw)
            return false
        }
        return true
    }

    /// Reads what the binary has written to the stdout pipe, then closes our end of it.
    func closePipeReader() {
        drainPipe()
        if pipeRead >= 0 { close(pipeRead) }
        pipeRead = -1
    }

    private func drainPipe() {
        guard pipeRead >= 0 else { return }
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = read(pipeRead, &chunk, chunk.count)
            guard count > 0 else { return }
            pipeBytes.append(contentsOf: chunk[..<count])
        }
    }
}

/// NUL-terminated copies of `strings`, valid for the duration of `body`.
private func withCStrings<Result>(
    _ strings: [String],
    _ body: ([UnsafeMutablePointer<CChar>?]) -> Result
) -> Result {
    let pointers: [UnsafeMutablePointer<CChar>?] = strings.map { strdup($0) } + [nil]
    defer { for pointer in pointers { free(pointer) } }
    return body(pointers)
}
