// Author: Yaroslav Stanislavyk
import Foundation
import Testing

@testable import SleepguardCore

/// The saved SleepDisabled value from com.apple.PowerManagement.plist.
/// Missing means "never written" (sleep enabled); present but malformed must never be guessed.
@Suite struct SavedSettingTests {
    static func plist(_ object: Any) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: object, format: .binary, options: 0)
    }

    @Test func missingFileMeansNeverSet() throws {
        #expect(try savedSleepDisabled(fromPlist: nil) == false)
    }

    @Test func fileWithoutSystemPowerSettingsMeansNeverSet() throws {
        let data = try Self.plist(["AC Power": ["Display Sleep Timer": 10]])
        #expect(try savedSleepDisabled(fromPlist: data) == false)
    }

    @Test func systemPowerSettingsWithoutTheKeyMeansNeverSet() throws {
        let data = try Self.plist(["SystemPowerSettings": ["Update DarkWakeBG Setting": true]])
        #expect(try savedSleepDisabled(fromPlist: data) == false)
    }

    @Test func realWorldShapeWithSleepDisabledFalse() throws {
        // Mirrors /Library/Preferences/com.apple.PowerManagement.plist on the author's Mac.
        let data = try Self.plist([
            "AC Power": [
                "DarkWakeBackgroundTasks": 1, "Disk Sleep Timer": 0, "Display Sleep Timer": 10,
                "System Sleep Timer": 0, "Wake On LAN": 1,
            ],
            "Battery Power": [
                "DarkWakeBackgroundTasks": 1, "Disk Sleep Timer": 10, "Display Sleep Timer": 2,
                "ReduceBrightness": 1, "System Sleep Timer": 1, "Wake On LAN": 0,
            ],
            "SystemPowerSettings": ["SleepDisabled": false, "Update DarkWakeBG Setting": true],
        ])
        #expect(try savedSleepDisabled(fromPlist: data) == false)
    }

    @Test func savedTrueReadsAsDisabled() throws {
        let data = try Self.plist(["SystemPowerSettings": ["SleepDisabled": true]])
        #expect(try savedSleepDisabled(fromPlist: data) == true)
    }

    @Test func integerOneReadsAsDisabled() throws {
        let data = try Self.plist(["SystemPowerSettings": ["SleepDisabled": 1]])
        #expect(try savedSleepDisabled(fromPlist: data) == true)
    }

    @Test func bytesThatAreNotAPlistAreUnreadable() {
        #expect(throws: PowerError.unreadable(what: "saved SleepDisabled", detail: "not a plist")) {
            try savedSleepDisabled(fromPlist: Data("not a plist".utf8))
        }
    }

    @Test func emptyFileIsUnreadable() {
        #expect(throws: PowerError.self) { try savedSleepDisabled(fromPlist: Data()) }
    }

    @Test func topLevelArrayIsUnreadable() throws {
        let data = try Self.plist([1, 2])
        #expect(throws: PowerError.self) { try savedSleepDisabled(fromPlist: data) }
    }

    @Test func systemPowerSettingsOfTheWrongTypeIsUnreadable() throws {
        let data = try Self.plist(["SystemPowerSettings": "yes"])
        #expect(throws: PowerError.self) { try savedSleepDisabled(fromPlist: data) }
    }

    @Test func sleepDisabledOfTheWrongTypeIsUnreadable() throws {
        let data = try Self.plist(["SystemPowerSettings": ["SleepDisabled": "yes"]])
        #expect(throws: PowerError.self) { try savedSleepDisabled(fromPlist: data) }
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
