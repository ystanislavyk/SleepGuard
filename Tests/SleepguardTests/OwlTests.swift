// Author: Yaroslav Stanislavyk
import Testing

@testable import SleepguardCore

/// The one-line owl. Expected frames and texts are hand-written literals.
@Suite struct OwlTests {
    static let calmOpen = "   {o,o}    "
    static let calmBlink = "   {-,-}    "

    @Test func calmOwlBlinksOnEveryEighthTick() {
        let frames = (0..<16).map { Owl.frame(.calm, tick: $0) }
        let expected = (0..<16).map { $0 % 8 == 7 ? Self.calmBlink : Self.calmOpen }
        #expect(frames == expected)
        #expect(frames[7] == "   {-,-}    ")
        #expect(frames[8] == "   {o,o}    ")
    }

    @Test(arguments: [
        (0, "{o,o}·······"),
        (3, "···{o,o}····"),
        (7, "·······{o,o}"),
        (8, "······{o,o}·"),
        (13, "·{o,o}······"),
        (14, "{o,o}·······"),
        (21, "·······{o,o}"),
    ])
    func patrollingOwlWalksTheTrackBackAndForth(_ row: (tick: Int, frame: String)) {
        #expect(Owl.frame(.patrol, tick: row.tick) == row.frame)
    }

    @Test func alarmedOwlFlapsItsWings() {
        #expect(Owl.frame(.alarm, tick: 0) == "  \\{O,O}/   ")
        #expect(Owl.frame(.alarm, tick: 1) == "  /{O,O}\\   ")
        #expect(Owl.frame(.alarm, tick: 2) == "  \\{O,O}/   ")
    }

    @Test func lostOwlBlinksRedAndDim() {
        #expect(Owl.frame(.lost, tick: 0) == "   {x,x}    ")
        #expect(Owl.frame(.lost, tick: 1) == "   {x,x}    ")
        #expect(Owl.color(.lost, tick: 0) == "\u{1B}[31m")
        #expect(Owl.color(.lost, tick: 1) == "\u{1B}[2m")
    }

    @Test(arguments: [(Mood.calm, "\u{1B}[32m"), (.patrol, "\u{1B}[33m"), (.alarm, "\u{1B}[31m")])
    func eachMoodHasItsColour(_ row: (mood: Mood, color: String)) {
        #expect(Owl.color(row.mood, tick: 0) == row.color)
        #expect(Owl.color(row.mood, tick: 1) == row.color)
    }

    /// A fixed-width cell keeps the status text from jumping while the owl moves.
    @Test(arguments: Mood.allCases)
    func everyFrameIsTwelveColumnsWide(_ mood: Mood) {
        for tick in 0..<30 {
            #expect(Owl.frame(mood, tick: tick).count == 12, "tick \(tick)")
        }
    }

    @Test(arguments: [
        (Battery(percent: 80, state: .charging), true, Mood.calm),
        (Battery(percent: 25, state: .charging), true, .calm),
        (Battery(percent: 26, state: .discharging), true, .patrol),
        (Battery(percent: 80, state: .acAttached), true, .patrol),
        (Battery(percent: 25, state: .discharging), true, .alarm),
        (Battery(percent: 20, state: .unknown), true, .alarm),
        (Battery(percent: 80, state: .charging), false, .lost),
        (Battery(percent: 22, state: .discharging), false, .lost),
    ])
    func moodPrecedenceIsLostThenAlarmThenPatrolThenCalm(_ row: (battery: Battery, guarding: Bool, mood: Mood)) {
        #expect(Owl.mood(battery: row.battery, guarding: row.guarding, zone: 25) == row.mood)
    }

    @Test(arguments: [
        (Mood.calm, Battery(percent: 80, state: .charging), 7980, "guarding · 80% ⚡ charging · 2h13m"),
        (.calm, Battery(percent: 100, state: .charged), 0, "guarding · 100% ⚡ charged · 0m"),
        (.calm, Battery(percent: 99, state: .finishingCharge), 60, "guarding · 99% ⚡ finishing charge · 1m"),
        (.patrol, Battery(percent: 64, state: .discharging), 780, "guarding · 64% 🔋 discharging · 13m"),
        (.patrol, Battery(percent: 30, state: .acAttached), 0, "guarding · 30% ⚡ AC attached, not charging · 0m"),
        (
            .alarm, Battery(percent: 24, state: .discharging), 3600,
            "guarding · 24% 🔋 discharging · 1h00m · stops at 20%"
        ),
        (.alarm, Battery(percent: 21, state: .unknown), 0, "guarding · 21% 🔋 unknown · 0m · stops at 20%"),
        (.lost, Battery(percent: 64, state: .discharging), 780, "NOT guarding · SleepDisabled=0 · 64% 🔋 discharging"),
    ])
    func statusTextNamesStatePercentAndUptime(_ row: (mood: Mood, battery: Battery, seconds: Int, text: String)) {
        let text = Owl.statusText(mood: row.mood, battery: row.battery, uptime: .seconds(row.seconds), floor: 20)
        #expect(text == row.text)
    }

    @Test(arguments: [
        (0, "0m"), (59, "0m"), (60, "1m"), (780, "13m"), (3599, "59m"),
        (3600, "1h00m"), (7500, "2h05m"), (7980, "2h13m"), (93_600, "26h00m"),
    ])
    func uptimeIsMinutesThenHoursWithPaddedMinutes(_ row: (seconds: Int, text: String)) {
        #expect(Owl.uptime(.seconds(row.seconds)) == row.text)
    }

    @Test func lineIsColouredFrameThenStatusText() {
        let line = Owl.line(
            mood: .calm, tick: 0, battery: Battery(percent: 80, state: .charging), uptime: .zero, floor: 20)
        #expect(line == "\u{1B}[32m   {o,o}    \u{1B}[0m guarding · 80% ⚡ charging · 0m")
    }
}
