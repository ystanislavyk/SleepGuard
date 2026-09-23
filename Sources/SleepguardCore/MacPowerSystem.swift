// Author: Yaroslav Stanislavyk
import Foundation
import IOKit
import IOKit.ps

/// The real machine: IOKit and the power-management plist for reads,
/// `/usr/bin/pmset` for writes.
public struct MacPowerSystem: PowerSystem {
    private let settings: Settings

    public init(settings: Settings) {
        self.settings = settings
    }

    public func readFlag() throws -> FlagReading {
        guard let kernel = Self.rootDomainBool("SleepDisabled") else {
            throw PowerError.unreadable(what: "kernel SleepDisabled", detail: "no IOPMrootDomain property")
        }
        // A missing file means never written: sleep is enabled.
        let bytes = try contentsIfPresent(of: settings.savedSettingsPath, what: "saved SleepDisabled")
        return FlagReading(kernel: kernel, saved: try savedSleepDisabled(fromPlist: bytes.map { Data($0) }))
    }

    public func readBattery() throws -> Battery {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
            let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef]
        else {
            throw PowerError.unreadable(what: "battery", detail: "IOPowerSources unavailable")
        }
        let descriptions = list.compactMap { source in
            IOPSGetPowerSourceDescription(blob, source)?.takeUnretainedValue() as? [String: Any]
        }
        return try Battery.from(powerSources: descriptions)
    }

    public func readLid() -> LidState {
        guard let closed = Self.rootDomainBool("AppleClamshellState") else { return .unknown }
        return closed ? .closed : .open
    }

    public func setFlag(_ value: Bool) async throws {
        try await PMSet.run(settings, ["-a", "disablesleep", value ? "1" : "0"])
    }

    public func sleepNow() async throws {
        try await PMSet.run(settings, ["sleepnow"])
    }

    /// A boolean property of `IOPMrootDomain`, or nil when it is missing or not a boolean.
    /// (The `pmset` path is shared with the test hook: see `PMSet` below.)
    static func rootDomainBool(_ key: String) -> Bool? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        let value = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue()
        return value as? Bool
    }
}
