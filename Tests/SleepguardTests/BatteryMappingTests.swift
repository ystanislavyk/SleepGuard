// Author: Yaroslav Stanislavyk
import Testing

@testable import SleepguardCore

/// IOPowerSources descriptions → Battery. Fixtures mirror the keys a real
/// internal battery description carries (IOPSKeys.h), not only the ones the mapping reads.
@Suite struct BatteryMappingTests {
    static var internalBattery: [String: Any] {
        [
            "Name": "InternalBattery-0",
            "Type": "InternalBattery",
            "Transport Type": "Internal",
            "Power Source ID": 22_544_483,
            "Is Present": true,
            "Current Capacity": 65,
            "Max Capacity": 100,
            "Is Charging": false,
            "Power Source State": "Battery Power",
            "Time to Empty": 112,
            "Time to Full Charge": 0,
        ]
    }

    static var ups: [String: Any] {
        [
            "Name": "CyberPower UPS",
            "Type": "UPS",
            "Transport Type": "USB",
            "Is Present": true,
            "Current Capacity": 100,
            "Max Capacity": 100,
            "Is Charging": false,
            "Power Source State": "AC Power",
        ]
    }

    static func battery(_ overrides: [String: Any]) -> [String: Any] {
        internalBattery.merging(overrides) { _, new in new }
    }

    @Test func dischargingOnBatteryPower() throws {
        let battery = try Battery.from(powerSources: [Self.battery([:])])
        #expect(battery == Battery(percent: 65, state: .discharging))
    }

    @Test func chargingOnACPower() throws {
        let battery = try Battery.from(powerSources: [
            Self.battery(["Is Charging": true, "Power Source State": "AC Power"])
        ])
        #expect(battery == Battery(percent: 65, state: .charging))
    }

    @Test func acPowerWithoutChargingIsAttachedNotCharging() throws {
        let battery = try Battery.from(powerSources: [Self.battery(["Power Source State": "AC Power"])])
        #expect(battery == Battery(percent: 65, state: .acAttached))
    }

    @Test func chargedWinsOverCharging() throws {
        let battery = try Battery.from(powerSources: [
            Self.battery([
                "Is Charged": true, "Is Charging": true, "Power Source State": "AC Power", "Current Capacity": 100,
            ])
        ])
        #expect(battery == Battery(percent: 100, state: .charged))
    }

    @Test func finishingChargeWinsOverCharging() throws {
        let battery = try Battery.from(powerSources: [
            Self.battery([
                "Is Finishing Charge": true, "Is Charging": true, "Power Source State": "AC Power",
                "Current Capacity": 99,
            ])
        ])
        #expect(battery == Battery(percent: 99, state: .finishingCharge))
    }

    @Test func unrecognisedPowerSourceStateIsUnknown() throws {
        let battery = try Battery.from(powerSources: [Self.battery(["Power Source State": "Off Line"])])
        #expect(battery == Battery(percent: 65, state: .unknown))
    }

    @Test(arguments: [
        (current: 4999, max: 10_000, expected: 50),
        (current: 4949, max: 10_000, expected: 49),
        (current: 120, max: 100, expected: 100),
        (current: 0, max: 100, expected: 0),
        (current: 3500, max: 5933, expected: 59),
    ])
    func percentIsRoundedAndClamped(_ sample: (current: Int, max: Int, expected: Int)) throws {
        let battery = try Battery.from(powerSources: [
            Self.battery(["Current Capacity": sample.current, "Max Capacity": sample.max])
        ])
        #expect(battery.percent == sample.expected)
    }

    @Test func zeroMaxCapacityIsUnreadable() {
        #expect(throws: PowerError.self) {
            try Battery.from(powerSources: [Self.battery(["Max Capacity": 0])])
        }
    }

    @Test func missingCurrentCapacityIsUnreadable() {
        var description = Self.internalBattery
        description.removeValue(forKey: "Current Capacity")
        #expect(throws: PowerError.self) { try Battery.from(powerSources: [description]) }
    }

    @Test func nonNumericCapacityIsUnreadable() {
        #expect(throws: PowerError.self) {
            try Battery.from(powerSources: [Self.battery(["Current Capacity": "65"])])
        }
    }

    @Test func onlyAUPSIsUnreadable() {
        #expect(throws: PowerError.self) { try Battery.from(powerSources: [Self.ups]) }
    }

    @Test func noPowerSourcesIsUnreadable() {
        #expect(throws: PowerError.unreadable(what: "battery", detail: "no internal battery")) {
            try Battery.from(powerSources: [])
        }
    }

    @Test func internalBatteryIsPickedWhenAUPSIsListedFirst() throws {
        let battery = try Battery.from(powerSources: [Self.ups, Self.battery(["Current Capacity": 42])])
        #expect(battery == Battery(percent: 42, state: .discharging))
    }

    @Test(arguments: [
        (BatteryState.charging, true), (.charged, true), (.finishingCharge, true),
        (.acAttached, false), (.discharging, false), (.unknown, false),
    ])
    func onlyChargingStatesAreSafe(_ row: (state: BatteryState, safe: Bool)) {
        #expect(row.state.isSafe == row.safe)
    }

    @Test(arguments: [
        (BatteryState.charging, true), (.charged, true), (.finishingCharge, true),
        (.acAttached, true), (.discharging, false), (.unknown, false),
    ])
    func externalPowerIsEverythingButDischargingAndUnknown(_ row: (state: BatteryState, external: Bool)) {
        #expect(row.state.onExternalPower == row.external)
    }
}
