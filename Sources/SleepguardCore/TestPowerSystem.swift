// Author: Yaroslav Stanislavyk
import Foundation

/// Runs `pmset` (the real one, or the test hook's mock) and maps the outcome to `PowerError`.
/// Both power systems use it, so the process tests exercise the path the real
/// machine takes.
enum PMSet {
    static func run(_ settings: Settings, _ arguments: [String]) async throws {
        let command = ([settings.pmsetPath] + arguments).joined(separator: " ")
        let result: SpawnResult
        do {
            result = try await Spawn.run(settings.pmsetPath, arguments, timeout: settings.commandTimeout)
        } catch SpawnError.timeout {
            throw PowerError.timeout(command: command)
        } catch SpawnError.launchFailed(let code) {
            throw PowerError.launchFailed(command: command, reason: String(cString: strerror(code)))
        }
        guard result.status == 0 else {
            throw PowerError.commandFailed(command: command, status: result.status, output: result.output)
        }
    }
}

/// The test hook's machine. Readings come from files in the test directory;
/// writes go through the same `pmset` path as the real machine, pointed at a mock script.
/// Used only when `SLEEPGUARD_TEST_DIR` is set.
public final class TestPowerSystem: PowerSystem {
    static let states: [String: BatteryState] = [
        "charging": .charging, "charged": .charged, "finishing": .finishingCharge,
        "ac": .acAttached, "discharging": .discharging,
    ]

    private let directory: String
    private let settings: Settings

    public init(directory: String, settings: Settings) {
        self.directory = directory
        self.settings = settings
    }

    public func readFlag() throws -> FlagReading {
        let kernel = try flag(named: "flag-kernel", what: "kernel SleepDisabled")
        let saved = try flag(named: "flag-saved", what: "saved SleepDisabled", whenMissing: false)
        return FlagReading(kernel: kernel, saved: saved)
    }

    public func readBattery() throws -> Battery {
        guard let text = try contents("battery", what: "battery") else {
            throw PowerError.unreadable(what: "battery", detail: "no battery file")
        }
        let parts = text.split(separator: " ")
        guard parts.count == 2, let percent = Int(parts[0]), (0...100).contains(percent),
            let state = Self.states[String(parts[1])]
        else {
            throw PowerError.unreadable(what: "battery", detail: "cannot parse \"\(text)\"")
        }
        return Battery(percent: percent, state: state)
    }

    public func readLid() -> LidState {
        switch try? contents("lid", what: "lid") {
        case "closed": .closed
        case "open": .open
        default: .unknown
        }
    }

    public func setFlag(_ value: Bool) async throws {
        try await PMSet.run(settings, ["-a", "disablesleep", value ? "1" : "0"])
    }

    public func sleepNow() async throws {
        try await PMSet.run(settings, ["sleepnow"])
    }

    /// The file's text without surrounding whitespace, or nil when it does not exist. A file that
    /// is there but cannot be read is unreadable, never missing.
    private func contents(_ name: String, what: String) throws -> String? {
        let path = (directory as NSString).appendingPathComponent(name)
        return try contentsIfPresent(of: path, what: what).map {
            String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// `0` or `1` from the file. A missing file gives `whenMissing`, or is unreadable without one.
    private func flag(named file: String, what: String, whenMissing: Bool? = nil) throws -> Bool {
        guard let text = try contents(file, what: what) else {
            if let whenMissing { return whenMissing }
            throw PowerError.unreadable(what: what, detail: "no \(file) file")
        }
        switch text {
        case "0": return false
        case "1": return true
        default: throw PowerError.unreadable(what: what, detail: "\(file) is \"\(text)\"")
        }
    }
}
