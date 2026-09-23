// Author: Yaroslav Stanislavyk

/// What the owl shows. Precedence: lost > alarm > patrol > calm.
public enum Mood: Sendable, Equatable, CaseIterable {
    case calm, patrol, alarm, lost
}

/// The one-line animated owl. Pure: frames and text only. Drawing them is
/// `Terminal`'s job.
public enum Owl {
    public static let cellWidth = 12
    public static let sleepingFrame = "{-,-} zZ"
    static let reset = "\u{1B}[0m"

    public static func mood(battery: Battery, guarding: Bool, zone: Int) -> Mood {
        if !guarding { return .lost }
        if Rules.inWarningZone(battery, zone: zone) { return .alarm }
        return battery.state.isSafe ? .calm : .patrol
    }

    /// Always exactly `cellWidth` characters, so the status text never moves.
    public static func frame(_ mood: Mood, tick: Int) -> String {
        let tick = tick.magnitude  // Never negative, so no repeat count below can trap.
        switch mood {
        case .calm:
            return tick % 8 == 7 ? "   {-,-}    " : "   {o,o}    "
        case .patrol:
            let phase = Int(tick % 14)
            let position = phase <= 7 ? phase : 14 - phase
            return String(repeating: "·", count: position) + "{o,o}" + String(repeating: "·", count: 7 - position)
        case .alarm:
            return tick % 2 == 0 ? "  \\{O,O}/   " : "  /{O,O}\\   "
        case .lost:
            return "   {x,x}    "
        }
    }

    /// An SGR colour sequence: calm green, patrol yellow, alarm red, lost blinking red/dim.
    public static func color(_ mood: Mood, tick: Int) -> String {
        switch mood {
        case .calm: "\u{1B}[32m"
        case .patrol: "\u{1B}[33m"
        case .alarm: "\u{1B}[31m"
        case .lost: tick.magnitude % 2 == 0 ? "\u{1B}[31m" : "\u{1B}[2m"
        }
    }

    public static func statusText(mood: Mood, battery: Battery, uptime: Duration, floor: Int) -> String {
        let icon = battery.state.onExternalPower ? "⚡" : "🔋"
        let reading = "\(battery.percent)% \(icon) \(battery.state.word)"
        switch mood {
        case .lost:
            return "NOT guarding · SleepDisabled=0 · \(reading)"
        case .alarm:
            return "guarding · \(reading) · \(Self.uptime(uptime)) · stops at \(floor)%"
        case .calm, .patrol:
            return "guarding · \(reading) · \(Self.uptime(uptime))"
        }
    }

    /// `13m` under an hour, otherwise hours plus two-digit minutes: `2h05m`.
    public static func uptime(_ duration: Duration) -> String {
        let minutes = max(0, Int(duration.components.seconds / 60))
        let hours = minutes / 60
        guard hours > 0 else { return "\(minutes)m" }
        let rest = minutes % 60
        return "\(hours)h" + (rest < 10 ? "0\(rest)" : "\(rest)") + "m"
    }

    public static func line(mood: Mood, tick: Int, battery: Battery, uptime: Duration, floor: Int) -> String {
        color(mood, tick: tick) + frame(mood, tick: tick) + reset + " "
            + statusText(mood: mood, battery: battery, uptime: uptime, floor: floor)
    }
}
