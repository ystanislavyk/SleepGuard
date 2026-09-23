// Author: Yaroslav Stanislavyk

/// Battery state, in the same words `pmset -g batt` uses.
public enum BatteryState: String, Sendable, CaseIterable {
    case charging, charged, finishingCharge, acAttached, discharging, unknown

    /// Only these keep the battery from draining. `acAttached` is not safe: a weak
    /// charger under load reports it while the battery still drains.
    public var isSafe: Bool {
        switch self {
        case .charging, .charged, .finishingCharge: true
        case .acAttached, .discharging, .unknown: false
        }
    }

    /// Chooses the ⚡ icon in the status line.
    public var onExternalPower: Bool {
        switch self {
        case .charging, .charged, .finishingCharge, .acAttached: true
        case .discharging, .unknown: false
        }
    }

    /// The state as the status line and the log say it.
    public var word: String {
        switch self {
        case .charging: "charging"
        case .charged: "charged"
        case .finishingCharge: "finishing charge"
        case .acAttached: "AC attached, not charging"
        case .discharging: "discharging"
        case .unknown: "unknown"
        }
    }
}

public struct Battery: Sendable, Equatable {
    public let percent: Int
    public let state: BatteryState

    public init(percent: Int, state: BatteryState) {
        self.percent = percent
        self.state = state
    }

    /// Picks the internal battery out of IOPowerSources descriptions.
    public static func from(powerSources: [[String: Any]]) throws -> Battery {
        guard let description = powerSources.first(where: { $0["Type"] as? String == "InternalBattery" }) else {
            throw PowerError.unreadable(what: "battery", detail: "no internal battery")
        }
        guard let current = description["Current Capacity"] as? Int,
            let maximum = description["Max Capacity"] as? Int, maximum > 0
        else {
            throw PowerError.unreadable(what: "battery", detail: "no valid capacity")
        }
        // Clamp while still a Double: converting an out-of-range Double to Int would trap.
        let ratio = (Double(current) * 100 / Double(maximum)).rounded()
        return Battery(percent: Int(min(100, max(0, ratio))), state: state(of: description))
    }

    private static func state(of description: [String: Any]) -> BatteryState {
        if description["Is Charged"] as? Bool == true { return .charged }
        if description["Is Finishing Charge"] as? Bool == true { return .finishingCharge }
        if description["Is Charging"] as? Bool == true { return .charging }
        switch description["Power Source State"] as? String {
        case "AC Power": return .acAttached
        case "Battery Power": return .discharging
        default: return .unknown
        }
    }
}
