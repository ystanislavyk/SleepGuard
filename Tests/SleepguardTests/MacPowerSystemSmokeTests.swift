// Author: Yaroslav Stanislavyk
import Foundation
import IOKit.ps
import Testing

@testable import SleepguardCore

/// The battery, flag and lid readings against the real Mac, read-only: nothing here writes or
/// needs root.
/// Expected values come from `pmset` and `ioreg`, independently of the code under test.
@Suite(.tags(.hardware)) @MainActor struct MacPowerSystemSmokeTests {
    nonisolated static var hasInternalBattery: Bool {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
            let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef]
        else { return false }
        return list.contains { source in
            let description = IOPSGetPowerSourceDescription(blob, source)?.takeUnretainedValue() as? [String: Any]
            return description?["Type"] as? String == "InternalBattery"
        }
    }

    static func output(of path: String, _ arguments: [String]) async throws -> [Substring] {
        try await Spawn.run(path, arguments, timeout: .seconds(10)).output.split(separator: "\n")
    }

    /// `pmset -g batt` words → the states the mapping must produce for the same data.
    static let pmsetStates: [String: BatteryState] = [
        "charging": .charging, "discharging": .discharging, "charged": .charged,
        "finishing charge": .finishingCharge, "AC attached": .acAttached,
    ]

    @Test(.enabled(if: hasInternalBattery))
    func batteryMatchesPmset() async throws {
        let lines = try await Self.output(of: "/usr/bin/pmset", ["-g", "batt"])
        // " -InternalBattery-0 (id=22544483)\t77%; charging; 0:56 remaining present: true"
        let line = try #require(lines.first { $0.contains("InternalBattery") })
        let match = try #require(line.firstMatch(of: /(\d+)%; ([^;]*)/))
        let expectedPercent = try #require(Int(match.1))
        let expectedState = try #require(Self.pmsetStates[String(match.2)])

        let battery = try MacPowerSystem(settings: Settings()).readBattery()
        #expect(abs(battery.percent - expectedPercent) <= 1, "the percent may tick between the two reads")
        #expect(battery.state == expectedState)
    }

    @Test func flagMatchesPmsetAndIoreg() async throws {
        // The saved value: the `SleepDisabled` line of `pmset -g`; absent means never written (0).
        let pmset = try await Self.output(of: "/usr/bin/pmset", ["-g"])
        let savedLine = pmset.first { $0.trimmingCharacters(in: .whitespaces).hasPrefix("SleepDisabled") }
        let saved = savedLine.map { $0.split(whereSeparator: \.isWhitespace).last == "1" } ?? false
        // The kernel value: `"SleepDisabled" = Yes|No` on IOPMrootDomain.
        let ioreg = try await Self.output(of: "/usr/sbin/ioreg", ["-r", "-n", "IOPMrootDomain", "-d", "1"])
        let kernelLine = try #require(ioreg.first { $0.contains("\"SleepDisabled\"") })
        let kernel = kernelLine.hasSuffix("Yes")

        let reading = try MacPowerSystem(settings: Settings()).readFlag()
        #expect(reading == FlagReading(kernel: kernel, saved: saved))
    }

    /// The saved value straight from the production plist, read by `plutil` independently of the
    /// parser under test. A missing key means never written (0).
    @Test func savedFlagMatchesPlutilOnTheProductionPlist() async throws {
        let path = Settings().savedSettingsPath
        try #require(FileManager.default.fileExists(atPath: path), "the production plist must be there to compare")
        let result = try await Spawn.run(
            "/usr/bin/plutil", ["-extract", "SystemPowerSettings.SleepDisabled", "raw", "-o", "-", path],
            timeout: .seconds(10))
        let value = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        let expected = result.status == 0 && (value == "true" || value == "1")
        #expect(try MacPowerSystem(settings: Settings()).readFlag().saved == expected, "plutil: \(result)")
    }

    @Test(.enabled(if: hasInternalBattery))
    func lidMatchesIoreg() async throws {
        let ioreg = try await Self.output(of: "/usr/sbin/ioreg", ["-r", "-k", "AppleClamshellState", "-d", "1"])
        let line = try #require(ioreg.first { $0.contains("\"AppleClamshellState\"") })
        let expected: LidState = line.hasSuffix("Yes") ? .closed : .open
        #expect(MacPowerSystem(settings: Settings()).readLid() == expected)
    }

    /// A saved-settings file that exists but cannot be read is unreadable, with the system's reason.
    @Test func unreadableSavedSettingsSayWhy() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        var settings = Settings()
        settings.savedSettingsPath = scratch.url.path  // A directory: it opens, but reading fails.
        #expect(throws: PowerError.unreadable(what: "saved SleepDisabled", detail: "Is a directory")) {
            try MacPowerSystem(settings: settings).readFlag()
        }
    }

    @Test func missingSavedSettingsMeanNeverWritten() throws {
        var settings = Settings()
        settings.savedSettingsPath = "/nonexistent/com.apple.PowerManagement.plist"
        #expect(try MacPowerSystem(settings: settings).readFlag().saved == false)
    }
}
