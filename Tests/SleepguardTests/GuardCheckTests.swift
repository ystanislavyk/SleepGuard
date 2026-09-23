// Author: Yaroslav Stanislavyk
import Darwin
import Foundation
import Testing

@testable import SleepguardCore

/// The periodic check, what gets logged, and the owl's status line. The
/// time limit turns a regression that waits forever into a failure.
@Suite(.timeLimit(.minutes(1))) @MainActor final class GuardCheckTests {
    let fixture: GuardFixture

    init() throws {
        fixture = try GuardFixture()
    }

    var power: FakePowerSystem { fixture.power }
    var logs: [String] { fixture.output.logs }

    /// Moves the clock past the next check (60 s by default) and ticks once.
    func checkAfter(_ sleepGuard: Guard, seconds: Int = 61) async -> Int32? {
        fixture.clock.advance(by: .seconds(seconds))
        return await sleepGuard.handle(.tick)
    }

    @Test func batteryIsReadOnlyWhenACheckIsDue() async throws {
        let sleepGuard = try await fixture.armedGuard()
        #expect(power.batteryReads == 1)
        fixture.clock.advance(by: .seconds(30))
        #expect(await sleepGuard.handle(.tick) == nil)
        #expect(power.batteryReads == 1)
        fixture.clock.advance(by: .seconds(31))  // t = 61: due
        #expect(await sleepGuard.handle(.tick) == nil)
        #expect(power.batteryReads == 2)
        fixture.clock.advance(by: .seconds(40))  // t = 101: next check is at 121
        #expect(await sleepGuard.handle(.tick) == nil)
        #expect(power.batteryReads == 2)
        fixture.clock.advance(by: .seconds(21))  // t = 122: due
        #expect(await sleepGuard.handle(.tick) == nil)
        #expect(power.batteryReads == 3)
    }

    @Test func dischargingToTheFloorStopsWithExitZeroAndRestores() async throws {
        let sleepGuard = try await fixture.armedGuard()
        power.battery = Battery(percent: 20, state: .discharging)
        #expect(await checkAfter(sleepGuard) == 0)
        #expect(logs.contains("battery 20% (discharging) <= 20%, exiting"))
        #expect(power.calls == ["setFlag(true)", "setFlag(false)"])
        #expect(!power.kernel && !power.saved)
        #expect(fixture.recordCleared)
    }

    @Test func chargingAtTheFloorKeepsRunning() async throws {
        let sleepGuard = try await fixture.armedGuard()
        power.battery = Battery(percent: 20, state: .charging)
        #expect(await checkAfter(sleepGuard) == nil)
        #expect(power.calls == ["setFlag(true)"])
    }

    @Test func acAttachedButNotChargingAtTheFloorStops() async throws {
        let sleepGuard = try await fixture.armedGuard()
        power.battery = Battery(percent: 20, state: .acAttached)
        #expect(await checkAfter(sleepGuard) == 0)
        #expect(logs.contains("battery 20% (AC attached, not charging) <= 20%, exiting"))
    }

    @Test func unreadableBatteryMidRunStopsWithAnErrorAndRestores() async throws {
        let sleepGuard = try await fixture.armedGuard()
        power.batteryError = .unreadable(what: "battery", detail: "no internal battery")
        #expect(await checkAfter(sleepGuard) == 1)
        #expect(logs.contains("error: cannot read battery: no internal battery, exiting"))
        #expect(power.calls.last == "setFlag(false)")
        #expect(fixture.recordCleared)
    }

    /// A restore that cannot be read back is not a restore: the record stays for the next start.
    @Test func unreadableFlagMidRunStopsAndKeepsTheRecord() async throws {
        let sleepGuard = try await fixture.armedGuard()
        power.flagError = .unreadable(what: "kernel SleepDisabled", detail: "no IOPMrootDomain property")
        #expect(await checkAfter(sleepGuard) == 1)
        #expect(logs.contains("error: cannot read kernel SleepDisabled: no IOPMrootDomain property, exiting"))
        #expect(power.calls.last == "setFlag(false)")
        #expect(fixture.stateFile == "pid=4242\noriginal=0\n")
    }

    @Test func flagChangedByAnotherProcessWarnsOnceAndIsNeverFought() async throws {
        let sleepGuard = try await fixture.armedGuard()
        let warning = "WARNING: SleepDisabled=0 was changed externally, the Mac may sleep"
        power.kernel = false
        #expect(await checkAfter(sleepGuard) == nil)
        #expect(await checkAfter(sleepGuard) == nil)
        #expect(logs.filter { $0 == warning }.count == 1)
        power.kernel = true
        #expect(await checkAfter(sleepGuard) == nil)
        #expect(await checkAfter(sleepGuard) == nil)
        #expect(logs.filter { $0 == "SleepDisabled is 1 again" }.count == 1)
        #expect(power.calls == ["setFlag(true)"])
    }

    @Test func aSavedOnlyChangeCountsAsLostToo() async throws {
        let sleepGuard = try await fixture.armedGuard()
        power.saved = false
        #expect(await checkAfter(sleepGuard) == nil)
        #expect(logs.last == "WARNING: SleepDisabled=0 was changed externally, the Mac may sleep")
        #expect(power.calls == ["setFlag(true)"])
    }

    @Test func batteryChangesAreLoggedAsStateStepAndZone() async throws {
        power.battery = Battery(percent: 64, state: .charging)
        let sleepGuard = try await fixture.armedGuard()
        let afterStart = logs.count

        power.battery = Battery(percent: 64, state: .discharging)
        #expect(await checkAfter(sleepGuard) == nil)
        power.battery = Battery(percent: 59, state: .discharging)
        #expect(await checkAfter(sleepGuard) == nil)
        power.battery = Battery(percent: 25, state: .discharging)
        #expect(await checkAfter(sleepGuard) == nil)

        #expect(
            Array(logs[afterStart...]) == [
                "battery: charging -> discharging, 64%",
                "battery 59%, discharging",
                "battery 25%, discharging",
                "battery 25%, will stop at 20%",
            ])
    }

    @Test func unchangedBatteryAfterArmingLogsNothing() async throws {
        let sleepGuard = try await fixture.armedGuard()
        let afterStart = logs.count
        #expect(await checkAfter(sleepGuard) == nil)
        #expect(logs.count == afterStart)
    }

    @Test func withoutTheOwlAnHourlyHeartbeatIsLogged() async throws {
        let sleepGuard = try await fixture.armedGuard()
        #expect(await checkAfter(sleepGuard, seconds: 3601) == nil)
        #expect(logs.last == "running for 1h00m, 80% charging")
    }

    @Test func withTheOwlThereIsNoHeartbeat() async throws {
        let owl = try GuardFixture(owl: true)
        let sleepGuard = try await owl.armedGuard()
        let afterStart = owl.output.logs.count
        owl.clock.advance(by: .seconds(3601))
        #expect(await sleepGuard.handle(.tick) == nil)
        #expect(owl.output.logs.count == afterStart)
    }

    @Test func withTheOwlEveryTickDrawsTheNextFrame() async throws {
        let owl = try GuardFixture(owl: true)
        let sleepGuard = try await owl.armedGuard()
        for _ in 0..<7 { #expect(await sleepGuard.handle(.tick) == nil) }
        let statuses = owl.output.statuses
        #expect(statuses.count == 8, "one frame when armed, then one per tick")
        #expect(statuses.first?.contains("{o,o}") == true)
        #expect(statuses.last?.contains("{-,-}") == true, "tick 7 blinks")
        #expect(statuses.last?.contains("guarding · 80% ⚡ charging · 0m") == true)
    }

    @Test func withTheOwlALostFlagShowsInTheStatusLine() async throws {
        let owl = try GuardFixture(owl: true)
        let sleepGuard = try await owl.armedGuard()
        owl.power.kernel = false
        owl.clock.advance(by: .seconds(61))
        #expect(await sleepGuard.handle(.tick) == nil)
        #expect(owl.output.statuses.last?.contains("NOT guarding · SleepDisabled=0") == true)
    }
}
