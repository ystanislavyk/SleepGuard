// Author: Yaroslav Stanislavyk

/// A battery change worth a log line.
public enum BatteryEvent: Equatable, Sendable {
    case stateChanged(from: BatteryState, to: BatteryState, percent: Int)
    /// The percent moved into another ten-percent band, in either direction.
    case step(percent: Int, state: BatteryState)
    case enteredWarningZone(percent: Int)
}

/// The battery rules, as pure functions of the readings.
public enum Rules {
    /// Stop at the floor unless the battery is actually charging.
    public static func shouldStop(_ battery: Battery, floor: Int) -> Bool {
        !battery.state.isSafe && battery.percent <= floor
    }

    public static func inWarningZone(_ battery: Battery, zone: Int) -> Bool {
        !battery.state.isSafe && battery.percent <= zone
    }

    /// Always in this order: state change, ten-percent step, warning zone entered.
    public static func batteryEvents(previous: Battery, current: Battery, zone: Int) -> [BatteryEvent] {
        var events: [BatteryEvent] = []
        if previous.state != current.state {
            events.append(.stateChanged(from: previous.state, to: current.state, percent: current.percent))
        }
        if previous.percent / 10 != current.percent / 10 {
            events.append(.step(percent: current.percent, state: current.state))
        }
        if !inWarningZone(previous, zone: zone) && inWarningZone(current, zone: zone) {
            events.append(.enteredWarningZone(percent: current.percent))
        }
        return events
    }
}
