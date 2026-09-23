// Author: Yaroslav Stanislavyk
import Darwin
import Testing

@testable import SleepguardCore

/// The test hook changes exactly test mode, the state file and `pmset` paths, the check interval
/// and the forced owl, only when SLEEPGUARD_TEST_DIR is set and non-empty, and only for a plain
/// user (not root, not set-ID). The production paths are pinned.
@Suite struct SettingsTests {
    typealias Identity = (euid: uid_t, uid: uid_t, egid: gid_t, gid: gid_t, allowed: Bool)

    static let identities: [Identity] = [
        (501, 501, 20, 20, true), (0, 0, 0, 0, false), (0, 501, 20, 20, false), (501, 0, 20, 20, false),
        (502, 501, 20, 20, false), (501, 501, 0, 20, false), (501, 501, 80, 20, false),
    ]

    @Test func testVariablesWithoutTestDirectoryChangeNothing() {
        let (settings, testDirectory) = Settings.fromEnvironment([
            "SLEEPGUARD_TEST_INTERVAL": "0.5",
            "SLEEPGUARD_TEST_OWL": "1",
        ])
        #expect(testDirectory == nil)
        #expect(settings == Settings())
    }

    @Test func emptyTestDirectoryIsTreatedAsAbsent() {
        let (settings, testDirectory) = Settings.fromEnvironment(["SLEEPGUARD_TEST_DIR": ""])
        #expect(testDirectory == nil)
        #expect(settings == Settings())
    }

    @Test func testDirectoryChangesExactlyTheDocumentedFields() {
        let (settings, testDirectory) = Settings.fromEnvironment([
            "SLEEPGUARD_TEST_DIR": "/scratch/run1",
            "SLEEPGUARD_TEST_INTERVAL": "0.5",
            "SLEEPGUARD_TEST_OWL": "1",
        ])
        var expected = Settings()
        expected.testMode = true
        expected.forceOwl = true
        expected.stateFilePath = "/scratch/run1/sleepguard.state"
        expected.pmsetPath = "/scratch/run1/pmset"
        expected.checkInterval = .milliseconds(500)
        #expect(testDirectory == "/scratch/run1")
        #expect(settings == expected)
    }

    @Test func trailingSlashInTestDirectoryDoesNotDoubleTheSeparator() {
        let settings = Settings.fromEnvironment(["SLEEPGUARD_TEST_DIR": "/scratch/run1/"]).settings
        #expect(settings.pmsetPath == "/scratch/run1/pmset")
        #expect(settings.stateFilePath == "/scratch/run1/sleepguard.state")
    }

    @Test(arguments: [nil, "", "abc", "-1", "0", "nan", "inf"] as [String?])
    func missingOrInvalidIntervalFallsBackToOneSecond(_ raw: String?) {
        var environment = ["SLEEPGUARD_TEST_DIR": "/scratch/run1"]
        if let raw { environment["SLEEPGUARD_TEST_INTERVAL"] = raw }
        #expect(Settings.fromEnvironment(environment).settings.checkInterval == .seconds(1))
    }

    /// An out-of-range value must never crash the conversion to milliseconds.
    @Test(arguments: [("1e300", 86_400_000), ("86401", 86_400_000), ("0.001", 10), ("1e-9", 10), ("0.5", 500)])
    func intervalIsClampedToTheDocumentedRange(_ row: (raw: String, milliseconds: Int)) {
        let settings = Settings.fromEnvironment([
            "SLEEPGUARD_TEST_DIR": "/scratch/run1",
            "SLEEPGUARD_TEST_INTERVAL": row.raw,
        ]).settings
        #expect(settings.checkInterval == .milliseconds(row.milliseconds))
    }

    @Test(arguments: ["0", "yes", "true", ""])
    func owlIsForcedOnlyByTheValueOne(_ raw: String) {
        let settings = Settings.fromEnvironment([
            "SLEEPGUARD_TEST_DIR": "/scratch/run1",
            "SLEEPGUARD_TEST_OWL": raw,
        ]).settings
        #expect(!settings.forceOwl)
    }

    /// The hook's `pmset` script runs with the guard's privileges, so the hook is refused as root
    /// and whenever the user or group ID is set (setuid or setgid).
    @Test(arguments: SettingsTests.identities)
    func theTestHookIsAllowedOnlyForAPlainUser(_ row: Identity) {
        #expect(Settings.testHookAllowed(euid: row.euid, uid: row.uid, egid: row.egid, gid: row.gid) == row.allowed)
    }

    /// With the owl off, ticks must still be fine enough for a check to run on time.
    @Test(arguments: [(60_000, false, 1000), (60_000, true, 500), (500, false, 500), (500, true, 500)])
    func theTickIsFineEnoughForTheCheckInterval(_ row: (interval: Int, owl: Bool, tick: Int)) {
        var settings = Settings()
        settings.checkInterval = .milliseconds(row.interval)
        #expect(settings.tick(owl: row.owl) == .milliseconds(row.tick))
    }

    /// A security contract: root executes `pmsetPath` and writes the state file.
    @Test func productionPathsArePinned() {
        let settings = Settings()
        #expect(settings.stateFilePath == "/var/db/sleepguard.state")
        #expect(settings.pmsetPath == "/usr/bin/pmset")
        #expect(settings.savedSettingsPath == "/Library/Preferences/com.apple.PowerManagement.plist")
    }
}
