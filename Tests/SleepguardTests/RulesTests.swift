// Author: Yaroslav Stanislavyk
import Testing

@testable import SleepguardCore

/// When to stop, when to warn, and which battery changes are logged.
@Suite struct RulesTests {
    @Test(arguments: [
        (Battery(percent: 20, state: .discharging), true),
        (Battery(percent: 20, state: .acAttached), true),
        (Battery(percent: 20, state: .unknown), true),
        (Battery(percent: 0, state: .discharging), true),
        (Battery(percent: 20, state: .charging), false),
        (Battery(percent: 20, state: .charged), false),
        (Battery(percent: 20, state: .finishingCharge), false),
        (Battery(percent: 21, state: .discharging), false),
    ])
    func stopsAtTheFloorUnlessCharging(_ row: (battery: Battery, stop: Bool)) {
        #expect(Rules.shouldStop(row.battery, floor: 20) == row.stop)
    }

    @Test(arguments: [
        (Battery(percent: 25, state: .discharging), true),
        (Battery(percent: 25, state: .acAttached), true),
        (Battery(percent: 26, state: .discharging), false),
        (Battery(percent: 25, state: .charging), false),
    ])
    func warningZoneCoversTheLastFivePercentWhileNotCharging(_ row: (battery: Battery, inZone: Bool)) {
        #expect(Rules.inWarningZone(row.battery, zone: 25) == row.inZone)
    }

    @Test func unchangedBatteryProducesNoEvents() {
        let battery = Battery(percent: 64, state: .discharging)
        #expect(Rules.batteryEvents(previous: battery, current: battery, zone: 25).isEmpty)
    }

    @Test func movingWithinTheSameTenPercentBandIsQuiet() {
        let events = Rules.batteryEvents(
            previous: Battery(percent: 64, state: .discharging),
            current: Battery(percent: 61, state: .discharging),
            zone: 25
        )
        #expect(events.isEmpty)
    }

    @Test func crossingATenPercentBoundaryDownwardIsAStep() {
        let events = Rules.batteryEvents(
            previous: Battery(percent: 60, state: .discharging),
            current: Battery(percent: 59, state: .discharging),
            zone: 25
        )
        #expect(events == [.step(percent: 59, state: .discharging)])
    }

    @Test func crossingATenPercentBoundaryUpwardIsAStep() {
        let events = Rules.batteryEvents(
            previous: Battery(percent: 59, state: .charging),
            current: Battery(percent: 60, state: .charging),
            zone: 25
        )
        #expect(events == [.step(percent: 60, state: .charging)])
    }

    @Test func stateChangeIsReportedBeforeTheStep() {
        let events = Rules.batteryEvents(
            previous: Battery(percent: 60, state: .charging),
            current: Battery(percent: 59, state: .discharging),
            zone: 25
        )
        #expect(
            events == [
                .stateChanged(from: .charging, to: .discharging, percent: 59),
                .step(percent: 59, state: .discharging),
            ])
    }

    @Test func enteringTheWarningZoneIsAnnouncedOnlyOnce() {
        let entering = Rules.batteryEvents(
            previous: Battery(percent: 26, state: .discharging),
            current: Battery(percent: 25, state: .discharging),
            zone: 25
        )
        let staying = Rules.batteryEvents(
            previous: Battery(percent: 25, state: .discharging),
            current: Battery(percent: 24, state: .discharging),
            zone: 25
        )
        #expect(entering == [.enteredWarningZone(percent: 25)])
        #expect(staying.isEmpty)
    }

    @Test func unpluggingInsideTheZoneReportsStateThenZone() {
        let events = Rules.batteryEvents(
            previous: Battery(percent: 25, state: .charging),
            current: Battery(percent: 25, state: .discharging),
            zone: 25
        )
        #expect(
            events == [
                .stateChanged(from: .charging, to: .discharging, percent: 25),
                .enteredWarningZone(percent: 25),
            ])
    }

    @Test func droppingAcrossABandIntoTheZoneReportsStepThenZone() {
        let events = Rules.batteryEvents(
            previous: Battery(percent: 31, state: .discharging),
            current: Battery(percent: 25, state: .discharging),
            zone: 25
        )
        #expect(
            events == [
                .step(percent: 25, state: .discharging),
                .enteredWarningZone(percent: 25),
            ])
    }
}
