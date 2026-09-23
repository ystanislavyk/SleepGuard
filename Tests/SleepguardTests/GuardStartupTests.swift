// Author: Yaroslav Stanislavyk
import Darwin
import Foundation
import Testing

@testable import SleepguardCore

/// Startup. Nothing on the system changes before arming, every refusal exits 1, and
/// no armed line is printed until the flag has been read back. The time limit turns a regression
/// that waits forever into a failure.
@Suite(.timeLimit(.minutes(1))) @MainActor final class GuardStartupTests {
    static let stuckFlagWarning =
        "WARNING: SleepDisabled=1, the Mac will not sleep with the lid closed "
        + "(if sleepguard is not running: sudo pmset -a disablesleep 0)"

    let fixture: GuardFixture

    init() throws {
        fixture = try GuardFixture()
    }

    var logs: [String] { fixture.output.logs }
    var power: FakePowerSystem { fixture.power }

    func noSystemChange() {
        #expect(power.calls.isEmpty)
        #expect(!fixture.stateFileExists)
    }

    /// Both places at 1, the way a dead run or a running instance leaves them.
    func flagAtOne() {
        power.kernel = true
        power.saved = true
    }

    func writeStateFile(_ text: String) throws {
        try text.write(toFile: fixture.statePath, atomically: false, encoding: .utf8)
    }

    @Test func notRootRefusesBeforeReadingAnything() async {
        fixture.isRoot = false
        #expect(await fixture.makeGuard().start() == 1)
        #expect(logs == ["root required: sudo /usr/local/bin/sleepguard"])
        #expect(power.flagReads == 0)
        #expect(power.batteryReads == 0)
        #expect(fixture.signalInstallations == 0)
        noSystemChange()
    }

    @Test func unreadableFlagRefuses() async {
        power.flagError = .unreadable(what: "kernel SleepDisabled", detail: "no IOPMrootDomain property")
        #expect(await fixture.makeGuard().start() == 1)
        #expect(logs == ["cannot read kernel SleepDisabled: no IOPMrootDomain property"])
        #expect(fixture.signalInstallations == 0)
        noSystemChange()
    }

    @Test func kernelAndSavedDisagreeingRefusesWithTheFix() async {
        power.kernel = true
        power.saved = false
        #expect(await fixture.makeGuard().start() == 1)
        #expect(logs == ["SleepDisabled is inconsistent: kernel=1, saved=0 (fix: sudo pmset -a disablesleep 0)"])
        noSystemChange()
    }

    @Test func savedOneWithKernelZeroIsInconsistentToo() async {
        power.kernel = false
        power.saved = true
        #expect(await fixture.makeGuard().start() == 1)
        #expect(logs == ["SleepDisabled is inconsistent: kernel=0, saved=1 (fix: sudo pmset -a disablesleep 0)"])
        noSystemChange()
    }

    @Test func unreadableBatteryRefuses() async {
        power.batteryError = .unreadable(what: "battery", detail: "no internal battery")
        #expect(await fixture.makeGuard().start() == 1)
        #expect(logs == ["cannot read battery: no internal battery"])
        noSystemChange()
    }

    /// A flag left at 1 by a dead run would otherwise go unnoticed when the guard refuses.
    @Test func unreadableBatteryWithTheFlagAtOneAlsoWarnsAboutIt() async {
        flagAtOne()
        power.batteryError = .unreadable(what: "battery", detail: "no internal battery")
        #expect(await fixture.makeGuard().start() == 1)
        #expect(logs == ["cannot read battery: no internal battery", Self.stuckFlagWarning])
        noSystemChange()
    }

    @Test func batteryAlreadyAtTheFloorRefuses() async {
        power.battery = Battery(percent: 20, state: .discharging)
        #expect(await fixture.makeGuard().start() == 1)
        #expect(logs == ["battery 20% (discharging) <= 20%, not starting"])
        #expect(fixture.signalInstallations == 0)
        noSystemChange()
    }

    @Test func batteryAtTheFloorWithTheFlagAtOneAlsoWarnsAboutIt() async {
        flagAtOne()
        power.battery = Battery(percent: 20, state: .discharging)
        #expect(await fixture.makeGuard().start() == 1)
        #expect(logs == ["battery 20% (discharging) <= 20%, not starting", Self.stuckFlagWarning])
        noSystemChange()
    }

    @Test func batteryAtTheFloorButChargingStarts() async {
        power.battery = Battery(percent: 20, state: .charging)
        #expect(await fixture.makeGuard().start() == nil)
        #expect(power.calls == ["setFlag(true)"])
    }

    /// The running instance explains the 1, so there is no stuck-flag warning.
    @Test func secondInstanceIsRefusedAndTheFirstIsLeftAlone() async throws {
        flagAtOne()
        let other = try StateFile.acquire(at: fixture.statePath).lock
        defer { other.release(clearing: true) }
        try other.write(StateRecord(pid: 777, original: false))

        #expect(await fixture.makeGuard().start() == 1)
        #expect(logs == ["already running (pid 777)"])
        #expect(power.calls.isEmpty)
        #expect(fixture.stateFile == "pid=777\noriginal=0\n")
    }

    @Test func corruptStateFileIsRefusedAndLeftUntouched() async throws {
        try writeStateFile("garbage")
        flagAtOne()
        #expect(await fixture.makeGuard().start() == 1)
        #expect(
            logs == [
                "state file is corrupt: \(fixture.statePath) (check pmset -g, then delete the file)",
                Self.stuckFlagWarning,
            ])
        #expect(power.calls.isEmpty)
        #expect(fixture.stateFile == "garbage")
    }

    @Test func stateFileThatCannotBeOpenedRefuses() async {
        fixture.settings.stateFilePath = fixture.scratch.path("missing/sleepguard.state")
        #expect(await fixture.makeGuard().start() == 1)
        #expect(logs == ["state file error \(fixture.statePath): open: No such file or directory"])
        #expect(power.calls.isEmpty)
    }

    @Test func happyPathArmsOnceRecordsTheOriginalAndSaysSoLast() async {
        #expect(await fixture.makeGuard().start() == nil)
        #expect(power.calls == ["setFlag(true)"])
        #expect(power.kernel && power.saved)
        #expect(fixture.stateFile == "pid=4242\noriginal=0\n")
        #expect(
            logs.last
                == "SleepDisabled=1 (was 0). Safe to close the lid. Floor 20%. Battery 80%, charging. Ctrl+C to stop.")
    }

    /// The restart race: the instance being replaced may restore the flag to 0 between
    /// the first read and the lock. The original must come from the read under the lock.
    @Test func theOriginalIsReadAgainOnceTheLockIsHeld() async throws {
        power.scriptedFlagReads = [FlagReading(kernel: true, saved: true)]
        let sleepGuard = fixture.makeGuard()
        #expect(await sleepGuard.start() == nil)
        #expect(logs.last?.hasPrefix("SleepDisabled=1 (was 0).") == true)
        #expect(fixture.stateFile == "pid=4242\noriginal=0\n")
        #expect(await sleepGuard.handle(.signal(SIGINT)) == 0)
        #expect(power.calls == ["setFlag(true)", "setFlag(false)"])
    }

    @Test func aFlagUnreadableOnceTheLockIsHeldRefuses() async {
        power.scriptedFlagReads = [FlagReading(kernel: false, saved: false)]
        power.flagError = .unreadable(what: "kernel SleepDisabled", detail: "no IOPMrootDomain property")
        #expect(await fixture.makeGuard().start() == 1)
        #expect(logs == ["cannot read kernel SleepDisabled: no IOPMrootDomain property"])
        #expect(power.calls.isEmpty)
        #expect(fixture.recordCleared)
    }

    @Test func aFlagInconsistentOnceTheLockIsHeldRefuses() async {
        power.scriptedFlagReads = [FlagReading(kernel: false, saved: false)]
        power.kernel = true
        #expect(await fixture.makeGuard().start() == 1)
        #expect(logs == ["SleepDisabled is inconsistent: kernel=1, saved=0 (fix: sudo pmset -a disablesleep 0)"])
        #expect(power.calls.isEmpty)
        #expect(fixture.recordCleared)
    }

    /// A dead run's record is the only way back to the original, so a refusal must keep it.
    @Test func aRefusalUnderTheLockKeepsADeadRunsRecord() async throws {
        try writeStateFile("pid=999\noriginal=0\n")
        power.scriptedFlagReads = [FlagReading(kernel: true, saved: true)]
        power.flagError = .unreadable(what: "kernel SleepDisabled", detail: "no IOPMrootDomain property")
        #expect(await fixture.makeGuard().start() == 1)
        #expect(power.calls.isEmpty)
        #expect(fixture.stateFile == "pid=999\noriginal=0\n")
    }

    @Test func staleRecordSuppliesTheOriginalToRestore() async throws {
        try writeStateFile("pid=999\noriginal=0\n")
        flagAtOne()
        let sleepGuard = fixture.makeGuard()

        #expect(await sleepGuard.start() == nil)
        #expect(logs.contains("previous run (pid 999) did not exit cleanly, will restore SleepDisabled=0 on exit"))
        #expect(logs.last?.hasPrefix("SleepDisabled=1 (was 0).") == true)
        #expect(fixture.stateFile == "pid=4242\noriginal=0\n")

        #expect(await sleepGuard.handle(.signal(SIGINT)) == 0)
        #expect(power.calls.last == "setFlag(false)")
        #expect(!power.kernel && !power.saved)
    }

    /// A dead run's original counts only while the flag it left is still 1. A
    /// flag already back at 0 was fixed by the user or a reboot, and must stay 0.
    @Test(arguments: [(false, true, false), (true, true, true), (true, false, false), (false, false, false)])
    func staleOriginalCountsOnlyWhileTheFlagIsOne(_ row: (recorded: Bool, now: Bool, restored: Bool)) async throws {
        try writeStateFile("pid=999\noriginal=\(row.recorded ? 1 : 0)\n")
        power.kernel = row.now
        power.saved = row.now
        let sleepGuard = fixture.makeGuard()
        #expect(await sleepGuard.start() == nil)
        let value = row.restored ? 1 : 0
        let recovery = "previous run (pid 999) did not exit cleanly, will restore SleepDisabled=\(value) on exit"
        #expect(logs.contains(recovery))
        #expect(fixture.stateFile == "pid=4242\noriginal=\(value)\n")
        #expect(await sleepGuard.handle(.signal(SIGINT)) == 0)
        #expect(power.calls == ["setFlag(true)", "setFlag(\(row.restored))"])
    }

    @Test func writeThatDoesNotTakeFailsWithoutAnArmedLineAndRestores() async {
        power.ignoredWrites = [true]
        #expect(await fixture.makeGuard().start() == 1)
        #expect(logs.contains("error: SleepDisabled did not turn on (kernel=0, saved=0), exiting"))
        #expect(!logs.contains { $0.contains("Safe to close the lid") })
        #expect(power.calls == ["setFlag(true)", "setFlag(false)"])
        #expect(fixture.recordCleared)
    }

    /// A write counts only when both places show it. A kernel that never follows fails the arm,
    /// even though the saved setting changed at once, and the error names the place that lagged.
    @Test func aKernelThatNeverFollowsFailsTheArm() async {
        power.kernelLagReads = 1000
        #expect(await fixture.makeGuard().start() == 1)
        #expect(logs.contains("error: SleepDisabled did not turn on (kernel=0, saved=1), exiting"))
        #expect(!logs.contains { $0.contains("Safe to close the lid") })
    }

    /// The error describes the final read: a flag that has become unreadable says so, instead of
    /// repeating what an earlier poll saw. (Reads: startup, under the lock, then the read-back.)
    @Test func anArmWhoseFinalReadFailsSaysTheFlagIsUnreadable() async {
        power.scriptedFlagReads = [
            FlagReading(kernel: false, saved: false), FlagReading(kernel: false, saved: false),
            FlagReading(kernel: false, saved: true),
        ]
        power.flagError = .unreadable(what: "kernel SleepDisabled", detail: "no IOPMrootDomain property")
        #expect(await fixture.makeGuard().start() == 1)
        #expect(logs.contains("error: SleepDisabled did not turn on (flag unreadable), exiting"))
    }

    @Test func pmsetFailingToArmFailsWithoutAnArmedLineAndRestores() async {
        power.failingWrites[true] = .commandFailed(
            command: "/usr/bin/pmset -a disablesleep 1", status: 1, output: "must be root")
        #expect(await fixture.makeGuard().start() == 1)
        #expect(logs.contains { $0.hasPrefix("error:") && $0.contains("must be root") })
        #expect(!logs.contains { $0.contains("Safe to close the lid") })
        #expect(power.calls == ["setFlag(true)", "setFlag(false)"])
        #expect(fixture.recordCleared)
    }

    /// A Ctrl+C during startup stops the guard before it touches the flag.
    @Test func aStopRequestedBeforeArmingStopsWithoutTouchingTheFlag() async {
        fixture.pendingStop = SIGINT
        #expect(await fixture.makeGuard().start() == 0)
        #expect(power.calls.isEmpty)
        #expect(logs == ["received SIGINT (Ctrl+C), exiting"])
        #expect(fixture.recordCleared)
        #expect(fixture.output.finished == ["{-,-} zZ  exiting"])
    }

    /// A stop that never touched the flag keeps a dead run's record for the next start. The flag
    /// stays at 1 while the original is 0, so this is no clean stop.
    @Test func aStopBeforeArmingKeepsADeadRunsRecord() async throws {
        try writeStateFile("pid=999\noriginal=0\n")
        flagAtOne()
        fixture.pendingStop = SIGTERM
        #expect(await fixture.makeGuard().start() == 1)
        #expect(power.calls.isEmpty)
        #expect(fixture.stateFile == "pid=4242\noriginal=0\n")
    }

    @Test func aStopRequestedDuringTheArmWriteRestoresAndNeverSaysArmed() async {
        power.onSetFlag = { [weak fixture] value in
            if value { fixture?.pendingStop = SIGTERM }
        }
        #expect(await fixture.makeGuard().start() == 0)
        #expect(power.calls == ["setFlag(true)", "setFlag(false)"])
        #expect(logs == ["received SIGTERM (kill), exiting", "restored: SleepDisabled=0"])
        #expect(fixture.recordCleared)
    }

    @Test func signalsAreInstalledOnceBeforeTheStateFileExists() async {
        #expect(await fixture.makeGuard().start() == nil)
        #expect(fixture.signalInstallations == 1)
        #expect(fixture.stateFileExistedWhenSignalsWereInstalled == false)
    }

    @Test func runningInsideTmuxWarnsAndContinues() async {
        fixture.multiplexer = "tmux"
        #expect(await fixture.makeGuard().start() == nil)
        #expect(
            logs.contains(
                "note: running inside tmux, closing the window will NOT stop sleepguard "
                    + "(stop with Ctrl+C here or sudo kill 4242)"))
    }

    @Test func testModeMarksTheArmedLine() async {
        fixture.settings.testMode = true
        #expect(await fixture.makeGuard().start() == nil)
        #expect(logs.last?.hasPrefix("[TEST] SleepDisabled=1 (was 0).") == true)
    }

    /// A stop that begins while the arm write is in flight waits for it, and then restores.
    /// Otherwise its restore could land first, and the arm write would leave the flag at 1 with
    /// no record.
    @Test func aStopThatBeginsDuringTheArmWriteWaitsForItThenRestores() async {
        let sleepGuard = fixture.makeGuard()
        var stop: Task<Int32?, Never>?
        power.writeDelays[true] = .milliseconds(50)
        power.writeDelays[false] = .milliseconds(50)  // The restore takes time, so an early return shows.
        power.onSetFlag = { [weak sleepGuard] value in
            if value, let sleepGuard { stop = Task { await sleepGuard.handle(.signal(SIGTERM)) } }
        }
        let started = await sleepGuard.start()
        // Before awaiting the stop: start() returns only once the stop has restored.
        #expect(!power.kernel && !power.saved)
        let stopped = await stop?.value
        #expect(started == 0)
        #expect(stopped == 0)
        #expect(power.calls == ["setFlag(true)", "setFlag(false)"])
        #expect(!power.kernel && !power.saved)
        #expect(!logs.contains { $0.contains("Safe to close the lid") })
        #expect(fixture.recordCleared)
    }

    @Test func aGuardThatHasStoppedNeverArms() async {
        let sleepGuard = fixture.makeGuard()
        #expect(await sleepGuard.fail("event stream ended") == 1)
        #expect(await sleepGuard.start() == 1)
        #expect(power.calls.isEmpty)
    }

    /// A stop before arming leaves a dead run's 1 in place, so it warns and exits 1, as a refusal would.
    @Test func aStopBeforeArmingWarnsWhenADeadRunLeftTheFlagAtOne() async throws {
        try writeStateFile("pid=999\noriginal=0\n")
        flagAtOne()
        fixture.pendingStop = SIGHUP
        #expect(await fixture.makeGuard().start() == 1)
        #expect(logs.last == Self.stuckFlagWarning)
    }

    /// The flag read under the lock failed, but the first read showed 1: that is still worth a warning.
    @Test func aFlagUnreadableUnderTheLockAfterReadingOneWarns() async {
        power.scriptedFlagReads = [FlagReading(kernel: true, saved: true)]
        power.flagError = .unreadable(what: "kernel SleepDisabled", detail: "no IOPMrootDomain property")
        #expect(await fixture.makeGuard().start() == 1)
        #expect(logs == ["cannot read kernel SleepDisabled: no IOPMrootDomain property", Self.stuckFlagWarning])
    }
}
