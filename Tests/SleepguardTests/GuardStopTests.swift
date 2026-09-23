// Author: Yaroslav Stanislavyk
import Darwin
import Foundation
import Testing

@testable import SleepguardCore

/// Stopping. Cleanup runs once, retries the restore, clears the record only after
/// a verified restore, puts a lid-closed Mac to sleep at the floor, and has the owl say the last
/// word. The time limit turns a regression that waits forever into a failure.
@Suite(.timeLimit(.minutes(1))) @MainActor final class GuardStopTests {
    let fixture: GuardFixture

    init() throws {
        fixture = try GuardFixture()
    }

    var power: FakePowerSystem { fixture.power }
    var logs: [String] { fixture.output.logs }

    /// Drives an armed guard to the 20% stop.
    func reachTheFloor(_ sleepGuard: Guard) async -> Int32? {
        power.battery = Battery(percent: 20, state: .discharging)
        fixture.clock.advance(by: .seconds(61))
        return await sleepGuard.handle(.tick)
    }

    @Test func signalStopRestoresOnceAndClearsTheRecord() async throws {
        let sleepGuard = try await fixture.armedGuard()
        #expect(await sleepGuard.handle(.signal(SIGINT)) == 0)
        #expect(logs.contains("received SIGINT (Ctrl+C), exiting"))
        #expect(logs.contains("restored: SleepDisabled=0"))
        #expect(power.calls == ["setFlag(true)", "setFlag(false)"])
        #expect(fixture.recordCleared)
    }

    /// A stop by any signal is a clean stop, so once the flag is restored the exit code is 0.
    @Test(arguments: [
        SIGHUP, SIGINT, SIGQUIT, SIGABRT, SIGALRM, SIGTERM, SIGTSTP, SIGXCPU, SIGVTALRM, SIGPROF, SIGUSR1, SIGUSR2,
    ])
    func everyStopSignalExitsZeroOnceRestored(_ signal: Int32) async throws {
        let sleepGuard = try await fixture.armedGuard()
        #expect(await sleepGuard.handle(.signal(signal)) == 0)
        #expect(!power.kernel && !power.saved)
    }

    @Test func restoreThatNeverTakesIsTriedThreeTimesAndKeepsTheRecord() async throws {
        let sleepGuard = try await fixture.armedGuard()
        power.ignoredWrites = [false]
        #expect(await sleepGuard.handle(.signal(SIGINT)) == 1)
        #expect(power.calls == ["setFlag(true)", "setFlag(false)", "setFlag(false)", "setFlag(false)"])
        #expect(
            logs.contains(
                "ERROR: could not restore SleepDisabled=0 after 3 attempts "
                    + "(kernel=1, saved=1; run: sudo pmset -a disablesleep 0)"))
        let next = try await StateFile.acquireEventually(at: fixture.statePath)
        defer { next.lock.release(clearing: true) }
        #expect(next.staleRecord == StateRecord(pid: 4242, original: false))
    }

    /// A restore whose read-back never gets a reading says so, rather than naming values.
    @Test func aRestoreThatCannotReadTheFlagSaysSo() async throws {
        let sleepGuard = try await fixture.armedGuard()
        power.flagError = .unreadable(what: "kernel SleepDisabled", detail: "no IOPMrootDomain property")
        #expect(await sleepGuard.handle(.signal(SIGINT)) == 1)
        #expect(
            logs.contains(
                "ERROR: could not restore SleepDisabled=0 after 3 attempts "
                    + "(flag unreadable; run: sudo pmset -a disablesleep 0)"))
        #expect(fixture.hasRecord)
    }

    @Test func restoreFailingWithAnErrorIsRetriedToo() async throws {
        let sleepGuard = try await fixture.armedGuard()
        power.failingWrites[false] = .commandFailed(
            command: "/usr/bin/pmset -a disablesleep 0", status: 1, output: "busy")
        #expect(await sleepGuard.handle(.signal(SIGTERM)) == 1)
        #expect(power.calls.filter { $0 == "setFlag(false)" }.count == 3)
        #expect(fixture.hasRecord)
    }

    @Test func restoreThatTakesOnTheSecondAttemptSucceeds() async throws {
        let sleepGuard = try await fixture.armedGuard()
        power.ignoreFirstWrites = [false: 1]
        #expect(await sleepGuard.handle(.signal(SIGINT)) == 0)
        #expect(power.calls == ["setFlag(true)", "setFlag(false)", "setFlag(false)"])
        #expect(logs.contains("restored: SleepDisabled=0"))
        #expect(fixture.recordCleared)
    }

    /// The owl's last line comes before sleepnow, so the terminal is complete
    /// when the Mac goes to sleep. The lid is read only here, at the floor.
    @Test func floorWithTheLidClosedPutsTheMacToSleepAfterRestoring() async throws {
        let sleepGuard = try await fixture.armedGuard()
        power.lid = .closed
        var finishedBeforeSleep: Int?
        power.onSleepNow = { [weak fixture] in finishedBeforeSleep = fixture?.output.finished.count }
        #expect(await reachTheFloor(sleepGuard) == 0)
        #expect(power.calls == ["setFlag(true)", "setFlag(false)", "sleepNow"])
        #expect(logs.contains("lid is closed, putting the Mac to sleep"))
        #expect(finishedBeforeSleep == 1, "the final line comes before sleepnow")
        #expect(power.lidReads == 1)
    }

    @Test func floorWithTheLidOpenDoesNotForceSleep() async throws {
        let sleepGuard = try await fixture.armedGuard()
        power.lid = .open
        #expect(await reachTheFloor(sleepGuard) == 0)
        #expect(!power.calls.contains("sleepNow"))
    }

    @Test func floorWithAnUnreadableLidSaysSoAndDoesNotForceSleep() async throws {
        let sleepGuard = try await fixture.armedGuard()
        power.lid = .unknown
        #expect(await reachTheFloor(sleepGuard) == 0)
        #expect(!power.calls.contains("sleepNow"))
        #expect(logs.contains("lid state unreadable, not forcing sleep"))
    }

    /// Restoring 1 means something else wants sleep off; forcing sleep would overrule it.
    @Test func floorRestoringOneDoesNotForceSleep() async throws {
        power.kernel = true
        power.saved = true
        power.lid = .closed
        let sleepGuard = try await fixture.armedGuard()
        #expect(await reachTheFloor(sleepGuard) == 0)
        #expect(power.calls == ["setFlag(true)", "setFlag(true)"])
    }

    /// A signal stop never forces sleep, and does not even read the lid.
    @Test func signalStopWithTheLidClosedDoesNotForceSleep() async throws {
        let sleepGuard = try await fixture.armedGuard()
        power.lid = .closed
        #expect(await sleepGuard.handle(.signal(SIGINT)) == 0)
        #expect(!power.calls.contains("sleepNow"))
        #expect(power.lidReads == 0)
    }

    @Test func floorWithAFailedRestoreDoesNotForceSleepAndExitsOne() async throws {
        let sleepGuard = try await fixture.armedGuard()
        power.lid = .closed
        power.ignoredWrites = [false]
        #expect(await reachTheFloor(sleepGuard) == 1)
        #expect(!power.calls.contains("sleepNow"))
    }

    @Test func stoppingTwiceRestoresOnceAndGivesTheSameCode() async throws {
        let sleepGuard = try await fixture.armedGuard()
        #expect(await sleepGuard.handle(.signal(SIGINT)) == 0)
        #expect(await sleepGuard.handle(.signal(SIGTERM)) == 0)
        #expect(await sleepGuard.handle(.tick) == 0)
        #expect(power.calls == ["setFlag(true)", "setFlag(false)"])
        #expect(logs.filter { $0.hasPrefix("received") }.count == 1)
        #expect(fixture.output.finished.count == 1)
    }

    /// Arming and restoring both wait until the kernel shows the value too, not only the saved
    /// setting.
    @Test func laggingKernelIsStillVerifiedOnArmAndRestore() async throws {
        power.kernelLagReads = 3
        let sleepGuard = try await fixture.armedGuard()
        #expect(power.kernel, "armed only once the kernel showed 1")
        #expect(await sleepGuard.handle(.signal(SIGINT)) == 0)
        #expect(!power.kernel, "restored only once the kernel showed 0")
        #expect(logs.contains("restored: SleepDisabled=0"))
        #expect(fixture.recordCleared)
    }

    @Test func theOwlSaysGoodnightWithTheOutcome() async throws {
        let owl = try GuardFixture(owl: true)
        let sleepGuard = try await owl.armedGuard()
        #expect(await sleepGuard.handle(.signal(SIGINT)) == 0)
        #expect(owl.output.finished == ["{-,-} zZ  restored SleepDisabled=0"])
    }

    @Test func theOwlReportsAFailedRestore() async throws {
        let owl = try GuardFixture(owl: true)
        let sleepGuard = try await owl.armedGuard()
        owl.power.ignoredWrites = [false]
        #expect(await sleepGuard.handle(.signal(SIGINT)) == 1)
        #expect(owl.output.finished == ["{-,-} zZ  SleepDisabled NOT restored (run: sudo pmset -a disablesleep 0)"])
    }

    @Test func aFailedArmFinishesTheOutputToo() async {
        power.ignoredWrites = [true]
        #expect(await fixture.makeGuard().start() == 1)
        #expect(fixture.output.finished == ["{-,-} zZ  restored SleepDisabled=0"])
    }

    /// Overlapping stops: a second stop that arrives while the first is restoring
    /// awaits it and gets its exit code, so the restore never runs twice. The restore write is
    /// held open, and the second stop is sent from inside it, so the two always overlap.
    @Test func overlappingStopsRestoreOnceAndShareTheExitCode() async throws {
        let sleepGuard = try await fixture.armedGuard()
        var second: Task<Int32?, Never>?
        power.writeDelays[false] = .milliseconds(50)
        power.onSetFlag = { [weak sleepGuard] value in
            if !value, second == nil, let sleepGuard { second = Task { await sleepGuard.handle(.signal(SIGTERM)) } }
        }
        let first = await sleepGuard.handle(.signal(SIGINT))
        let secondCode = await second?.value
        #expect(first == 0)
        #expect(secondCode == 0)
        #expect(power.calls == ["setFlag(true)", "setFlag(false)"])
        #expect(logs.filter { $0.hasPrefix("received") }.count == 1)
        #expect(fixture.output.finished.count == 1)
    }

    /// As above with a restore that fails: the overlapping stop must get the first stop's 1, which only
    /// the finished cleanup knows. A stop that returned early, or with a code of its own, gets 0.
    @Test func anOverlappingStopGetsTheCodeOfAFailedRestore() async throws {
        let sleepGuard = try await fixture.armedGuard()
        var second: Task<Int32?, Never>?
        power.ignoredWrites = [false]
        power.writeDelays[false] = .milliseconds(50)
        power.onSetFlag = { [weak sleepGuard] value in
            if !value, second == nil, let sleepGuard { second = Task { await sleepGuard.handle(.signal(SIGTERM)) } }
        }
        let first = await sleepGuard.handle(.signal(SIGINT))
        let secondCode = await second?.value
        #expect(first == 1)
        #expect(secondCode == 1)
        #expect(power.calls.filter { $0 == "setFlag(false)" }.count == 3, "one cleanup's three attempts")
        #expect(logs.filter { $0.hasPrefix("received") }.count == 1)
    }

    /// `main`'s fallback: an event stream that ends still goes through a proper stop.
    @Test func failStopsWithTheErrorAndRestores() async throws {
        let sleepGuard = try await fixture.armedGuard()
        #expect(await sleepGuard.fail("event stream ended") == 1)
        #expect(logs.contains("error: event stream ended, exiting"))
        #expect(logs.contains("restored: SleepDisabled=0"))
        #expect(fixture.recordCleared)
    }

    @Test func failAfterAStopReturnsThatStopsCode() async throws {
        let sleepGuard = try await fixture.armedGuard()
        #expect(await sleepGuard.handle(.signal(SIGINT)) == 0)
        #expect(await sleepGuard.fail("event stream ended") == 0)
        #expect(power.calls == ["setFlag(true)", "setFlag(false)"])
    }

    /// `pmset` may report an error and still apply the value. The read-back decides.
    @Test func aRestoreThatReportsAnErrorButTookIsARestore() async throws {
        let sleepGuard = try await fixture.armedGuard()
        power.failingAfterApplyWrites[false] = .commandFailed(
            command: "/usr/bin/pmset -a disablesleep 0", status: 1, output: "late")
        #expect(await sleepGuard.handle(.signal(SIGINT)) == 0)
        #expect(power.calls == ["setFlag(true)", "setFlag(false)"])
        #expect(logs.contains("attempt 1: /usr/bin/pmset -a disablesleep 0 exited with status 1: late"))
        #expect(logs.contains("restored: SleepDisabled=0"))
        #expect(fixture.recordCleared)
    }

    @Test func restoreAttemptsAreSpacedByTheRetryDelay() async throws {
        fixture.settings.restoreRetryDelay = .milliseconds(200)
        fixture.settings.readBackTimeout = .milliseconds(5)
        fixture.settings.readBackPoll = .milliseconds(5)
        let sleepGuard = try await fixture.armedGuard()
        power.ignoredWrites = [false]
        #expect(await sleepGuard.handle(.signal(SIGINT)) == 1)
        let restores = power.writeTimes.filter { !$0.value }.map { $0.at }
        #expect(restores.count == 3)
        for (earlier, later) in zip(restores, restores.dropFirst()) {
            #expect(earlier.duration(to: later) >= .milliseconds(200))
        }
    }

    @Test func aFailedSleepNowIsLoggedAndTheFloorStillExitsZero() async throws {
        let sleepGuard = try await fixture.armedGuard()
        power.lid = .closed
        power.sleepNowError = .commandFailed(command: "/usr/bin/pmset sleepnow", status: 1, output: "denied")
        #expect(await reachTheFloor(sleepGuard) == 0)
        #expect(power.calls.last == "sleepNow")
        #expect(logs.last == "could not put the Mac to sleep: /usr/bin/pmset sleepnow exited with status 1: denied")
    }
}
