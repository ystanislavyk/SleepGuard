// Author: Yaroslav Stanislavyk
import Foundation

@testable import SleepguardCore

/// A clock that only moves when a test says so.
@MainActor final class TestClock {
    private(set) var now = ContinuousClock.now

    func advance(by duration: Duration) {
        now = now.advanced(by: duration)
    }
}

/// Shared setup for the `Guard` suites: a fake machine, captured output, a manual clock, a scratch
/// state file, and short delays so retries do not slow the tests down.
@MainActor final class GuardFixture {
    let scratch: Scratch
    let power = FakePowerSystem()
    let output: CapturingOutput
    let clock = TestClock()
    var settings: Settings
    var isRoot = true
    var multiplexer: String?
    /// What the guard's "stop requested" check reports: a stop signal that arrived during startup.
    var pendingStop: Int32?
    private(set) var signalInstallations = 0
    private(set) var stateFileExistedWhenSignalsWereInstalled: Bool?

    init(owl: Bool = false) throws {
        scratch = try Scratch()
        output = CapturingOutput(owl: owl)
        settings = Settings()
        settings.stateFilePath = scratch.path("sleepguard.state")
        settings.readBackTimeout = .milliseconds(50)
        settings.readBackPoll = .milliseconds(5)
        settings.restoreRetryDelay = .milliseconds(10)
    }

    deinit { scratch.remove() }

    var statePath: String { settings.stateFilePath }
    var stateFile: String? { try? String(contentsOfFile: statePath, encoding: .utf8) }
    var stateFileExists: Bool { FileManager.default.fileExists(atPath: statePath) }
    /// Whether the state file holds a record. A cleared state file is empty.
    var hasRecord: Bool { !(stateFile ?? "").isEmpty }
    /// The state file is there and empty: the record was cleared, and the file was not deleted
    /// (every instance must lock the same file).
    var recordCleared: Bool { stateFile == "" }

    func makeGuard() -> Guard {
        let clock = clock
        let environment = Guard.Environment(
            isRoot: isRoot, multiplexer: multiplexer, argv0: "/usr/local/bin/sleepguard", pid: 4242,
            now: { clock.now }, stopRequested: { [self] in pendingStop })
        return Guard(
            settings: settings, power: power, output: output, environment: environment,
            installSignals: { [self] in
                signalInstallations += 1
                stateFileExistedWhenSignalsWereInstalled = stateFileExists
            })
    }

    struct StartFailed: Error, CustomStringConvertible {
        let code: Int32
        let logs: [String]
        var description: String { "start() returned \(code); logs: \(logs)" }
    }

    /// A guard that has already started and armed successfully. Throws (failing just that test)
    /// rather than trapping, which would take the whole test run down.
    func armedGuard() async throws -> Guard {
        let sleepGuard = makeGuard()
        if let code = await sleepGuard.start() { throw StartFailed(code: code, logs: output.logs) }
        return sleepGuard
    }
}
