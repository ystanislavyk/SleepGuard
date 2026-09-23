// Author: Yaroslav Stanislavyk
import Foundation
import Testing

@testable import SleepguardCore

/// The saved SleepDisabled value, from `SystemPowerSettings` as cfprefsd serves it.
/// Missing means "never written" (sleep enabled); present but malformed must never be guessed.
@Suite struct SavedSettingTests {
    /// A value as CFPreferences hands it over: real CF types (CFBoolean, CFNumber), made by a
    /// property-list round trip rather than Swift literals.
    static func served(_ object: Any) throws -> Any {
        let data = try PropertyListSerialization.data(fromPropertyList: object, format: .binary, options: 0)
        return try PropertyListSerialization.propertyList(from: data, format: nil)
    }

    @Test func missingSettingsMeanNeverSet() throws {
        #expect(try savedSleepDisabled(fromSettings: nil) == false)
    }

    @Test func settingsWithoutTheKeyMeanNeverSet() throws {
        let settings = try Self.served(["Update DarkWakeBG Setting": true])
        #expect(try savedSleepDisabled(fromSettings: settings) == false)
    }

    @Test func realWorldShapeWithSleepDisabledFalse() throws {
        // Mirrors SystemPowerSettings on the author's Mac.
        let settings = try Self.served(["SleepDisabled": false, "Update DarkWakeBG Setting": true])
        #expect(try savedSleepDisabled(fromSettings: settings) == false)
    }

    @Test func savedTrueReadsAsDisabled() throws {
        let settings = try Self.served(["SleepDisabled": true, "Update DarkWakeBG Setting": true])
        #expect(try savedSleepDisabled(fromSettings: settings) == true)
    }

    @Test func integerOneReadsAsDisabled() throws {
        let settings = try Self.served(["SleepDisabled": 1])
        #expect(try savedSleepDisabled(fromSettings: settings) == true)
    }

    @Test func settingsThatAreNotADictionaryAreUnreadable() throws {
        let settings = try Self.served("yes")
        let error = PowerError.unreadable(
            what: "saved SleepDisabled", detail: "SystemPowerSettings is not a dictionary")
        #expect(throws: error) { try savedSleepDisabled(fromSettings: settings) }
    }

    @Test func settingsThatAreAListAreUnreadable() throws {
        let settings = try Self.served([1, 2])
        #expect(throws: PowerError.self) { try savedSleepDisabled(fromSettings: settings) }
    }

    @Test func sleepDisabledOfTheWrongTypeIsUnreadable() throws {
        let settings = try Self.served(["SleepDisabled": "yes"])
        let error = PowerError.unreadable(what: "saved SleepDisabled", detail: "SleepDisabled is not a boolean")
        #expect(throws: error) { try savedSleepDisabled(fromSettings: settings) }
    }
}

/// How power errors read in the log.
@Suite struct PowerErrorMessageTests {
    @Test(arguments: [
        (
            PowerError.unreadable(what: "battery", detail: "no internal battery"),
            "cannot read battery: no internal battery"
        ),
        (
            .commandFailed(command: "/usr/bin/pmset -a disablesleep 1", status: 1, output: "must be root"),
            "/usr/bin/pmset -a disablesleep 1 exited with status 1: must be root"
        ),
        (
            .launchFailed(command: "/usr/bin/pmset sleepnow", reason: "Permission denied"),
            "could not run /usr/bin/pmset sleepnow: Permission denied"
        ),
        (.timeout(command: "/usr/bin/pmset sleepnow"), "/usr/bin/pmset sleepnow did not finish in time"),
    ])
    func messagesReadAsDocumented(_ row: (error: PowerError, message: String)) {
        #expect(row.error.message == row.message)
    }

    /// Outside text can neither add lines nor send escape sequences to the terminal.
    @Test func outsideTextIsTrimmedAndCleaned() {
        let error = PowerError.commandFailed(command: "pmset", status: 1, output: "  line one\n\u{1B}[31mline two\t\n")
        #expect(error.message == "pmset exited with status 1: line one??[31mline two")
    }

    @Test func nonASCIITextIsReplacedToo() {
        let error = PowerError.unreadable(what: "battery", detail: "cannot parse \"é\"")
        #expect(error.message == "cannot read battery: cannot parse \"?\"")
    }

    @Test func longOutputIsCutTo200Characters() {
        let error = PowerError.commandFailed(command: "pmset", status: 1, output: String(repeating: "x", count: 500))
        #expect(error.message == "pmset exited with status 1: " + String(repeating: "x", count: 200))
    }
}

/// A write only counts as done when the kernel and the saved setting agree.
@Suite struct FlagReadingTests {
    @Test(arguments: [
        (FlagReading(kernel: true, saved: true), true),
        (FlagReading(kernel: false, saved: false), true),
        (FlagReading(kernel: true, saved: false), false),
        (FlagReading(kernel: false, saved: true), false),
    ])
    func consistentOnlyWhenBothAgree(_ row: (reading: FlagReading, consistent: Bool)) {
        #expect(row.reading.isConsistent == row.consistent)
    }

    @Test(arguments: [
        (FlagReading(kernel: true, saved: true), true, true),
        (FlagReading(kernel: true, saved: false), true, false),
        (FlagReading(kernel: false, saved: true), true, false),
        (FlagReading(kernel: false, saved: false), false, true),
        (FlagReading(kernel: false, saved: false), true, false),
    ])
    func matchesRequiresBothPlaces(_ row: (reading: FlagReading, value: Bool, matches: Bool)) {
        #expect(row.reading.matches(row.value) == row.matches)
    }
}
