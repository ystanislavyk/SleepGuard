// Author: Yaroslav Stanislavyk
import Foundation

/// Constants for one run. Unit tests construct it with short delays; the environment test hook,
/// `fromEnvironment`, changes only test mode, the state file and `pmset` paths, the check interval
/// and the forced owl.
public struct Settings: Sendable, Equatable {
    public var batteryFloor = 20
    public var warningZone = 25
    public var checkInterval: Duration = .seconds(60)
    public var owlTick: Duration = .milliseconds(500)
    public var heartbeatInterval: Duration = .seconds(3600)
    public var restoreAttempts = 3
    public var restoreRetryDelay: Duration = .seconds(1)
    public var readBackTimeout: Duration = .seconds(1)
    public var readBackPoll: Duration = .milliseconds(50)
    public var commandTimeout: Duration = .seconds(10)
    public var stateFilePath = "/var/db/sleepguard.state"
    public var pmsetPath = "/usr/bin/pmset"
    public var savedSettingsPath = "/Library/Preferences/com.apple.PowerManagement.plist"
    public var testMode = false
    public var forceOwl = false

    public init() {}

    /// How often events tick. With the owl off it is still at most a second, so a
    /// check that falls due just after a tick does not wait a whole further interval.
    public func tick(owl: Bool) -> Duration {
        owl ? owlTick : min(checkInterval, .seconds(1))
    }

    /// Test hook. Honoured only when `SLEEPGUARD_TEST_DIR` is set and non-empty.
    /// `sudo`'s env_reset removes these variables, so a real run never sees them.
    public static func fromEnvironment(
        _ environment: [String: String]
    ) -> (settings: Settings, testDirectory: String?) {
        var settings = Settings()
        guard let directory = environment["SLEEPGUARD_TEST_DIR"], !directory.isEmpty else {
            return (settings, nil)
        }
        let base = directory as NSString
        settings.testMode = true
        settings.stateFilePath = base.appendingPathComponent("sleepguard.state")
        settings.pmsetPath = base.appendingPathComponent("pmset")
        settings.checkInterval = interval(from: environment["SLEEPGUARD_TEST_INTERVAL"]) ?? .seconds(1)
        settings.forceOwl = environment["SLEEPGUARD_TEST_OWL"] == "1"
        return (settings, directory)
    }

    /// The hook runs its `pmset` script with the guard's privileges, so it is refused
    /// as root and whenever the user or group ID is set (setuid, setgid). A leftover variable under
    /// `sudo -E` would otherwise run a fake guard, and a permissive sudoers rule or a set-ID install
    /// would let the caller's script run with those privileges.
    public static func testHookAllowed(euid: uid_t, uid: uid_t, egid: gid_t, gid: gid_t) -> Bool {
        euid != 0 && euid == uid && egid == gid
    }

    /// Seconds, clamped to 0.01…86400: an out-of-range value must never crash the conversion.
    private static func interval(from raw: String?) -> Duration? {
        guard let raw, let seconds = Double(raw), seconds.isFinite, seconds > 0 else { return nil }
        return .milliseconds(Int((min(max(seconds, 0.01), 86_400) * 1000).rounded()))
    }
}
