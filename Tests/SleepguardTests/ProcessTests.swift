// Author: Yaroslav Stanislavyk
import Darwin
import Foundation
import Testing

@testable import SleepguardCore

/// The built binary, run the way a terminal runs it, against the test hook. Tests in this suite
/// run one at a time, but other suites still run in parallel, so timing budgets keep a margin.
/// Disabled as root: a root test run must never be able to reach the real flag, even through a
/// regression in the hook's wiring.
@Suite(
    .serialized, .tags(.process),
    .enabled(if: geteuid() != 0, "as root a hook regression could reach the real flag"))
struct ProcessTests {
    static let armed = "SleepDisabled=1 (was"
    static let hideCursor = "\u{1B}[?25l"
    static let showCursor = "\u{1B}[?25h"
    static let clearLine = "\r\u{1B}[K"
    static let clearScreen = "\u{1B}[3J\u{1B}[H\u{1B}[2J"

    /// Arms, then restores on SIGTERM. Everything goes to stdout, in plain ASCII without escape
    /// sequences (a file gets no clear), and nothing to stderr.
    @Test(.timeLimit(.minutes(1)))
    func armedRunStoppedByKillRestoresTheFlag() async throws {
        let run = try SleepguardRun()
        try run.start(separateStderr: true)
        try await run.waitForOutput("[TEST] SleepDisabled=1 (was 0)")
        #expect(run.file("flag-kernel") == "1", "\(run.diagnostics)")
        #expect(run.file("flag-saved") == "1", "\(run.diagnostics)")
        run.signal(SIGTERM)
        #expect(try await run.waitForExit() == .exited(0), "\(run.diagnostics)")
        #expect(run.file("flag-kernel") == "0", "\(run.diagnostics)")
        #expect(run.file("flag-saved") == "0", "\(run.diagnostics)")
        #expect(run.calls == ["disablesleep 1", "disablesleep 0"], "\(run.diagnostics)")
        #expect(run.output.contains("restored: SleepDisabled=0"), "\(run.diagnostics)")
        let plainASCII = run.output.unicodeScalars.allSatisfy { $0.isASCII }
        #expect(plainASCII, "\(run.diagnostics)")
        #expect(!run.output.contains("\u{1B}"), "\(run.diagnostics)")
        #expect(run.stderrOutput.isEmpty, "stderr: \(run.stderrOutput)")
        #expect(!run.hasRecord)
    }

    /// Every stop signal is a clean stop, so the process exits 0 rather than dying by it.
    @Test(
        .timeLimit(.minutes(1)),
        arguments: [
            SIGHUP, SIGINT, SIGQUIT, SIGABRT, SIGALRM, SIGTERM, SIGTSTP, SIGXCPU, SIGVTALRM, SIGPROF, SIGUSR1, SIGUSR2,
        ])
    func everyStopSignalToTheGroupRestoresAndExitsZero(_ signal: Int32) async throws {
        let run = try SleepguardRun()
        try run.start()
        try await run.waitForOutput(Self.armed)
        run.signalGroup(signal)
        #expect(try await run.waitForExit() == .exited(0), "\(run.diagnostics)")
        #expect(run.file("flag-saved") == "0", "\(run.diagnostics)")
        #expect(run.file("flag-kernel") == "0", "\(run.diagnostics)")
        #expect(!run.hasRecord)
    }

    /// The signal must not wait for the next check.
    @Test(.timeLimit(.minutes(1)))
    func ctrlCIsHonouredWithinOneSecondWhileAThirtySecondCheckIsPending() async throws {
        let run = try SleepguardRun(interval: 30)
        try run.start()
        try await run.waitForOutput(Self.armed)
        let sent = ContinuousClock.now
        run.signalGroup(SIGINT)
        #expect(try await run.waitForExit(timeout: .seconds(1)) == .exited(0), "\(run.diagnostics)")
        #expect(sent.duration(to: .now) < .seconds(1))
        #expect(run.file("flag-saved") == "0", "\(run.diagnostics)")
    }

    /// Whatever was there before is what comes back.
    @Test(.timeLimit(.minutes(1)))
    func originalOneIsRestoredAsOne() async throws {
        let run = try SleepguardRun(kernel: "1", saved: "1")
        try run.start()
        try await run.waitForOutput("SleepDisabled=1 (was 1)")
        run.signalGroup(SIGINT)
        #expect(try await run.waitForExit() == .exited(0), "\(run.diagnostics)")
        #expect(run.calls == ["disablesleep 1", "disablesleep 1"], "\(run.diagnostics)")
        #expect(run.file("flag-saved") == "1")
        #expect(run.file("flag-kernel") == "1")
    }

    /// A saved setting that was never written counts as 0.
    @Test(.timeLimit(.minutes(1)))
    func missingSavedSettingCountsAsZero() async throws {
        let run = try SleepguardRun(saved: nil)
        try run.start()
        try await run.waitForOutput("SleepDisabled=1 (was 0)")
        run.signalGroup(SIGINT)
        #expect(try await run.waitForExit() == .exited(0), "\(run.diagnostics)")
        #expect(run.file("flag-saved") == "0", "\(run.diagnostics)")
    }

    @Test(.timeLimit(.minutes(1)))
    func dischargingToTheFloorMidRunExitsZeroAndRestores() async throws {
        let run = try SleepguardRun(battery: "30 discharging")
        try run.start()
        try await run.waitForOutput(Self.armed)
        try run.write("battery", "20 discharging")
        #expect(try await run.waitForExit() == .exited(0), "\(run.diagnostics)")
        #expect(run.output.contains("battery 20% (discharging) <= 20%, exiting"), "\(run.diagnostics)")
        #expect(run.file("flag-saved") == "0", "\(run.diagnostics)")
    }

    /// A check must see a below-floor value while charging, log it, and keep running.
    @Test(.timeLimit(.minutes(1)))
    func chargingBelowTheFloorIsCheckedAndKeepsRunning() async throws {
        let run = try SleepguardRun(battery: "20 charging", interval: 0.5)
        try run.start()
        try await run.waitForOutput(Self.armed)
        try run.write("battery", "19 charging")
        try await run.waitForOutput("battery 19%, charging")
        #expect(run.isRunning, "\(run.diagnostics)")
        run.signalGroup(SIGINT)
        #expect(try await run.waitForExit() == .exited(0), "\(run.diagnostics)")
    }

    /// Attached but not charging is not safe.
    @Test(.timeLimit(.minutes(1)))
    func acAttachedButNotChargingAtTheFloorExitsZero() async throws {
        let run = try SleepguardRun(battery: "30 ac")
        try run.start()
        try await run.waitForOutput(Self.armed)
        try run.write("battery", "20 ac")
        #expect(try await run.waitForExit() == .exited(0), "\(run.diagnostics)")
        #expect(run.file("flag-saved") == "0", "\(run.diagnostics)")
    }

    @Test(.timeLimit(.minutes(1)))
    func floorWithTheLidClosedSleepsTheMacAfterRestoring() async throws {
        let run = try SleepguardRun(battery: "30 discharging", lid: "closed")
        try run.start()
        try await run.waitForOutput(Self.armed)
        try run.write("battery", "20 discharging")
        #expect(try await run.waitForExit() == .exited(0), "\(run.diagnostics)")
        #expect(run.calls == ["disablesleep 1", "disablesleep 0", "sleepnow"], "\(run.diagnostics)")
    }

    @Test(.timeLimit(.minutes(1)))
    func floorWithTheLidOpenDoesNotSleepTheMac() async throws {
        let run = try SleepguardRun(battery: "30 discharging", lid: "open")
        try run.start()
        try await run.waitForOutput(Self.armed)
        try run.write("battery", "20 discharging")
        #expect(try await run.waitForExit() == .exited(0), "\(run.diagnostics)")
        #expect(run.calls == ["disablesleep 1", "disablesleep 0"], "\(run.diagnostics)")
    }

    /// Restoring 1 means something else wants sleep off.
    @Test(.timeLimit(.minutes(1)))
    func floorRestoringOneDoesNotSleepTheMac() async throws {
        let run = try SleepguardRun(battery: "30 discharging", kernel: "1", saved: "1", lid: "closed")
        try run.start()
        try await run.waitForOutput(Self.armed)
        try run.write("battery", "20 discharging")
        #expect(try await run.waitForExit() == .exited(0), "\(run.diagnostics)")
        #expect(run.calls == ["disablesleep 1", "disablesleep 1"], "\(run.diagnostics)")
    }

    @Test(.timeLimit(.minutes(1)))
    func refusesToStartAtTheFloor() async throws {
        let run = try SleepguardRun(battery: "20 discharging")
        try run.start()
        #expect(try await run.waitForExit() == .exited(1), "\(run.diagnostics)")
        #expect(run.output.contains("battery 20% (discharging) <= 20%, not starting"), "\(run.diagnostics)")
        #expect(run.calls.isEmpty)
        #expect(!run.stateFileExists)
    }

    @Test(.timeLimit(.minutes(1)))
    func refusesWhenTheBatteryCannotBeRead() async throws {
        let run = try SleepguardRun(battery: nil)
        try run.start()
        #expect(try await run.waitForExit() == .exited(1), "\(run.diagnostics)")
        #expect(run.output.contains("cannot read battery"), "\(run.diagnostics)")
        #expect(run.calls.isEmpty)
        #expect(!run.stateFileExists)
    }

    @Test(.timeLimit(.minutes(1)))
    func refusesWhenTheKernelFlagCannotBeRead() async throws {
        let run = try SleepguardRun(kernel: nil)
        try run.start()
        #expect(try await run.waitForExit() == .exited(1), "\(run.diagnostics)")
        #expect(run.output.contains("cannot read kernel SleepDisabled"), "\(run.diagnostics)")
        #expect(run.calls.isEmpty)
        #expect(!run.stateFileExists)
    }

    @Test(.timeLimit(.minutes(1)))
    func refusesWhenKernelAndSavedDisagree() async throws {
        let run = try SleepguardRun(kernel: "1", saved: "0")
        try run.start()
        #expect(try await run.waitForExit() == .exited(1), "\(run.diagnostics)")
        #expect(run.output.contains("SleepDisabled is inconsistent: kernel=1, saved=0"), "\(run.diagnostics)")
        #expect(run.calls.isEmpty)
        #expect(!run.stateFileExists)
    }

    /// The root check is the very first thing, so its hint is the only line.
    @Test(.timeLimit(.minutes(1)))
    func withoutTheHookANormalUserIsRefusedBeforeAnythingElse() async throws {
        let run = try SleepguardRun()
        try run.start(testHook: false)
        let binary = try productsDirectory(containing: "sleepguard").appendingPathComponent("sleepguard").path
        #expect(try await run.waitForExit() == .exited(1), "\(run.diagnostics)")
        let lines = run.output.split(separator: "\n")
        #expect(lines.count == 1, "\(run.diagnostics)")
        #expect(lines.first?.hasSuffix("  root required: sudo \(binary)") == true, "\(run.diagnostics)")
    }

    /// No armed line unless the flag really became 1.
    @Test(.timeLimit(.minutes(1)))
    func flagThatWillNotSetExitsOneWithoutAnArmedLineAndRestores() async throws {
        let run = try SleepguardRun()
        try run.write("ignore-set", "1")
        try run.start()
        #expect(try await run.waitForExit() == .exited(1), "\(run.diagnostics)")
        let error = "error: SleepDisabled did not turn on (kernel=0, saved=0), exiting"
        #expect(run.output.contains(error), "\(run.diagnostics)")
        #expect(!run.output.contains("Safe to close the lid"), "\(run.diagnostics)")
        #expect(run.calls == ["disablesleep 1", "disablesleep 0"], "\(run.diagnostics)")
        #expect(run.file("flag-saved") == "0")
        #expect(!run.hasRecord)
    }

    @Test(.timeLimit(.minutes(1)))
    func batteryBecomingUnreadableMidRunExitsOneAndRestores() async throws {
        let run = try SleepguardRun()
        try run.start()
        try await run.waitForOutput(Self.armed)
        try run.write("battery", "garbage")
        #expect(try await run.waitForExit() == .exited(1), "\(run.diagnostics)")
        #expect(run.output.contains("error: cannot read battery"), "\(run.diagnostics)")
        #expect(run.file("flag-saved") == "0", "\(run.diagnostics)")
        #expect(!run.hasRecord)
    }

    @Test(.timeLimit(.minutes(1)))
    func secondInstanceIsRefusedAndTheFirstKeepsGuarding() async throws {
        let first = try SleepguardRun()
        try first.start()
        try await first.waitForOutput(Self.armed)
        let second = SleepguardRun(sharingDirectoryOf: first)
        try second.start()
        #expect(try await second.waitForExit() == .exited(1), "\(second.diagnostics)")
        #expect(second.output.contains("already running (pid \(first.pid))"), "\(second.diagnostics)")
        #expect(first.isRunning, "\(first.diagnostics)")
        #expect(first.file("flag-saved") == "1")
        #expect(first.calls == ["disablesleep 1"], "\(first.diagnostics)")
        first.signalGroup(SIGINT)
        #expect(try await first.waitForExit() == .exited(0), "\(first.diagnostics)")
        #expect(first.file("flag-saved") == "0")
    }

    /// The record of a dead run supplies the original, not the stale 1.
    @Test(.timeLimit(.minutes(1)))
    func staleRecordFromADeadRunRestoresTheRealOriginal() async throws {
        let run = try SleepguardRun(kernel: "1", saved: "1")
        try run.write("sleepguard.state", "pid=999\noriginal=0\n")
        try run.start()
        try await run.waitForOutput("SleepDisabled=1 (was 0)")
        #expect(run.output.contains("previous run (pid 999) did not exit cleanly"), "\(run.diagnostics)")
        run.signalGroup(SIGINT)
        #expect(try await run.waitForExit() == .exited(0), "\(run.diagnostics)")
        #expect(run.file("flag-saved") == "0", "\(run.diagnostics)")
        #expect(run.file("flag-kernel") == "0", "\(run.diagnostics)")
    }

    /// A second Ctrl+C, or the window closing, during the restore must not stop it.
    @Test(.timeLimit(.minutes(1)), arguments: [SIGINT, SIGHUP])
    func secondSignalDuringASlowRestoreDoesNotStopIt(_ second: Int32) async throws {
        let run = try SleepguardRun()
        try run.start()
        try await run.waitForOutput(Self.armed)
        try run.write("set-delay", "1")
        run.signalGroup(SIGINT)
        try await run.waitForCall("disablesleep 0")
        run.signalGroup(second)
        // Proof that the second signal landed while the restore was still in flight.
        #expect(run.isRunning, "\(run.diagnostics)")
        #expect(run.file("flag-saved") == "1", "\(run.diagnostics)")
        #expect(try await run.waitForExit() == .exited(0), "\(run.diagnostics)")
        #expect(run.file("flag-saved") == "0", "\(run.diagnostics)")
        #expect(run.file("flag-kernel") == "0", "\(run.diagnostics)")
        #expect(!run.hasRecord)
    }

    @Test(.timeLimit(.minutes(1)))
    func restoreThatKeepsFailingIsTriedThreeTimesAndKeepsTheRecord() async throws {
        let run = try SleepguardRun()
        try run.start()
        try await run.waitForOutput(Self.armed)
        try run.write("ignore-set", "0")
        run.signalGroup(SIGINT)
        #expect(try await run.waitForExit(timeout: .seconds(20)) == .exited(1), "\(run.diagnostics)")
        #expect(run.calls.filter { $0 == "disablesleep 0" }.count == 3, "\(run.diagnostics)")
        let error =
            "ERROR: could not restore SleepDisabled=0 after 3 attempts (kernel=1, saved=1; run: sudo pmset -a disablesleep 0)"
        #expect(run.output.contains(error), "\(run.diagnostics)")
        #expect(run.file("sleepguard.state")?.contains("original=0") == true, "\(run.diagnostics)")
    }

    /// The kernel may follow pmset a moment later.
    @Test(.timeLimit(.minutes(1)))
    func laggingKernelIsStillVerified() async throws {
        let run = try SleepguardRun()
        try run.write("kernel-lag", "0.3")
        try run.start()
        try await run.waitForOutput(Self.armed)
        #expect(run.file("flag-kernel") == "1", "\(run.diagnostics)")
        run.signalGroup(SIGINT)
        #expect(try await run.waitForExit() == .exited(0), "\(run.diagnostics)")
        #expect(run.output.contains("restored: SleepDisabled=0"), "\(run.diagnostics)")
        #expect(run.file("flag-kernel") == "0", "\(run.diagnostics)")
    }

    /// Another process changing the flag is reported; the guard keeps running and never resets it.
    @Test(.timeLimit(.minutes(1)))
    func flagChangedByAnotherProcessIsReportedAndNotFought() async throws {
        let run = try SleepguardRun()
        try run.start()
        try await run.waitForOutput(Self.armed)
        try run.write("flag-kernel", "0")
        try await run.waitForOutput("WARNING: SleepDisabled=0 was changed externally, the Mac may sleep")
        #expect(run.isRunning, "\(run.diagnostics)")
        #expect(run.calls == ["disablesleep 1"], "\(run.diagnostics)")
        run.signalGroup(SIGINT)
        #expect(try await run.waitForExit() == .exited(0), "\(run.diagnostics)")
    }

    /// A vanished reader (say, a killed `tee`) must not skip the restore.
    @Test(.timeLimit(.minutes(1)))
    func deadOutputPipeDoesNotStopTheRestore() async throws {
        let run = try SleepguardRun()
        try run.start(stdoutPipe: true)
        try await run.waitForOutput(Self.armed)
        run.closePipeReader()
        run.signal(SIGTERM)
        #expect(try await run.waitForExit() == .exited(0), "\(run.diagnostics)")
        #expect(run.file("flag-saved") == "0", "\(run.diagnostics)")
        #expect(run.file("flag-kernel") == "0", "\(run.diagnostics)")
        #expect(!run.hasRecord)
    }

    /// The status line is cleared, the owl has the last line, and the cursor comes back.
    @Test(.timeLimit(.minutes(1)))
    func owlLeavesAVisibleCursorAfterCtrlC() async throws {
        let run = try SleepguardRun(owl: true)
        try run.start()
        try await run.waitForOutput(Self.hideCursor)
        run.signalGroup(SIGINT)
        #expect(try await run.waitForExit() == .exited(0), "\(run.diagnostics)")
        let ending = Self.clearLine + "{-,-} zZ  restored SleepDisabled=0\n" + Self.showCursor
        #expect(run.output.hasSuffix(ending), "\(run.diagnostics)")
    }

    @Test(.timeLimit(.minutes(1)))
    func owlLeavesAVisibleCursorAfterTheFloorStop() async throws {
        let run = try SleepguardRun(battery: "30 discharging", owl: true)
        try run.start()
        try await run.waitForOutput(Self.hideCursor)
        try run.write("battery", "20 discharging")
        #expect(try await run.waitForExit() == .exited(0), "\(run.diagnostics)")
        let ending = Self.clearLine + "{-,-} zZ  restored SleepDisabled=0\n" + Self.showCursor
        #expect(run.output.hasSuffix(ending), "\(run.diagnostics)")
    }

    /// A terminal is cleared first thing at launch, so the window shows only this run.
    @Test(.timeLimit(.minutes(1)))
    func aTerminalIsClearedFirstThingAtLaunch() async throws {
        let run = try SleepguardRun(owl: true)
        try run.start()
        try await run.waitForOutput(Self.armed)
        #expect(run.output.hasPrefix(Self.clearScreen), "\(run.diagnostics)")
        run.signalGroup(SIGINT)
        #expect(try await run.waitForExit() == .exited(0), "\(run.diagnostics)")
    }

    /// A refusal clears the terminal too, before its line.
    @Test(.timeLimit(.minutes(1)))
    func aRefusalClearsTheTerminalBeforeItsLine() async throws {
        let run = try SleepguardRun(battery: "20 discharging", owl: true)
        try run.start()
        #expect(try await run.waitForExit() == .exited(1), "\(run.diagnostics)")
        #expect(run.output.hasPrefix(Self.clearScreen), "\(run.diagnostics)")
        #expect(run.output.contains("battery 20% (discharging) <= 20%, not starting"), "\(run.diagnostics)")
    }

    @Test(.timeLimit(.minutes(1)))
    func corruptStateFileIsRefusedAndLeftUntouched() async throws {
        let run = try SleepguardRun()
        try run.write("sleepguard.state", "garbage")
        try run.start()
        #expect(try await run.waitForExit() == .exited(1), "\(run.diagnostics)")
        #expect(run.output.contains("state file is corrupt"), "\(run.diagnostics)")
        #expect(run.file("sleepguard.state") == "garbage")
        #expect(run.calls.isEmpty)
    }

    /// With stdout and stderr closed, the state file could become descriptor 1 and
    /// collect log lines. The restore is held open, so the record is inspected at a moment when the
    /// armed line and the stop's line have both been written, with no timing guess.
    @Test(.timeLimit(.minutes(1)))
    func closedStandardOutputKeepsTheStateFileClean() async throws {
        let run = try SleepguardRun()
        try run.start(closedOutput: true)
        try await run.waitForFile("flag-kernel", toHold: "1")
        try run.write("set-delay", "1")
        run.signal(SIGTERM)
        try await run.waitForCall("disablesleep 0")
        #expect(run.file("sleepguard.state") == "pid=\(run.pid)\noriginal=0", "\(run.diagnostics)")
        #expect(try await run.waitForExit() == .exited(0), "\(run.diagnostics)")
        #expect(run.file("flag-saved") == "0", "\(run.diagnostics)")
        #expect(!run.hasRecord)
    }

    /// Started from a shell that ignores SIGCHLD. macOS keeps the ignore across exec but
    /// drops its automatic reaping (verified with a probe), so every `pmset` status is still collected,
    /// and the guard resets SIGCHLD itself too. This guards that platform behaviour.
    @Test(.timeLimit(.minutes(1)))
    func anInheritedSIGCHLDIgnoreDoesNotBreakPmset() async throws {
        let run = try SleepguardRun()
        try run.start(ignoringSIGCHLD: true)
        try await run.waitForOutput(Self.armed)
        run.signalGroup(SIGINT)
        #expect(try await run.waitForExit() == .exited(0), "\(run.diagnostics)")
        #expect(run.output.contains("restored: SleepDisabled=0"), "\(run.diagnostics)")
        #expect(run.file("flag-saved") == "0", "\(run.diagnostics)")
    }

    /// Background terminal I/O signals must not suspend the guard with the flag at 1.
    @Test(.timeLimit(.minutes(1)))
    func terminalIOSignalsDoNotSuspendTheGuard() async throws {
        let run = try SleepguardRun()
        try run.start()
        try await run.waitForOutput(Self.armed)
        run.signalGroup(SIGTTIN)
        run.signalGroup(SIGTTOU)
        try await Task.sleep(for: .milliseconds(300))
        run.signalGroup(SIGINT)
        #expect(try await run.waitForExit(timeout: .seconds(3)) == .exited(0), "\(run.diagnostics)")
        #expect(run.file("flag-saved") == "0", "\(run.diagnostics)")
    }

    /// A terminal that stops taking output (Ctrl+S, a frozen terminal app) must not hold
    /// up the stop. The test fills the terminal's queue itself, then sends SIGTERM. Nothing reads the
    /// terminal until the guard has exited (`diagnostics` would).
    @Test(.timeLimit(.minutes(1)))
    func aStalledTerminalDoesNotHoldUpTheRestore() async throws {
        let terminal = try PseudoTerminal()
        let run = try SleepguardRun(owl: true)
        try run.start(terminal: terminal)
        try await run.waitForOutput(Self.armed)
        try terminal.stall()
        try await Task.sleep(for: .seconds(1))  // Frames fall due meanwhile, and must not block.
        run.signal(SIGTERM)
        // The restore starts at once: a stop never waits for the terminal, not even briefly.
        try await run.waitForCall("disablesleep 0", timeout: .seconds(1))
        #expect(try await run.waitForExit(timeout: .seconds(5)) == .exited(0))
        #expect(run.file("flag-saved") == "0", "\(run.diagnostics)")
        #expect(run.file("flag-kernel") == "0", "\(run.diagnostics)")
        #expect(!run.hasRecord)
    }

    /// SIGKILL skips all cleanup, so the flag and the record stay. The next run recovers
    /// the original from the record and restores it.
    @Test(.timeLimit(.minutes(1)))
    func aKilledRunIsRecoveredByTheNextOne() async throws {
        let first = try SleepguardRun()
        try first.start()
        try await first.waitForOutput(Self.armed)
        first.signal(SIGKILL)
        #expect(try await first.waitForExit() == .signaled(SIGKILL))
        #expect(first.file("flag-saved") == "1")
        #expect(first.file("sleepguard.state") == "pid=\(first.pid)\noriginal=0")

        let second = SleepguardRun(sharingDirectoryOf: first)
        try second.start()
        try await second.waitForOutput("SleepDisabled=1 (was 0)")
        let recovery = "previous run (pid \(first.pid)) did not exit cleanly, will restore SleepDisabled=0 on exit"
        #expect(second.output.contains(recovery), "\(second.diagnostics)")
        second.signalGroup(SIGINT)
        #expect(try await second.waitForExit() == .exited(0), "\(second.diagnostics)")
        #expect(second.file("flag-saved") == "0")
        #expect(second.file("flag-kernel") == "0")
        #expect(!second.hasRecord)
    }
}
