// Author: Yaroslav Stanislavyk
import Foundation
import Testing

@testable import SleepguardCore

/// The file-backed power system behind the test hook, the mock `pmset`, and the
/// `pmset` error mapping shared with `MacPowerSystem`.
@MainActor final class TestPowerSystemTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
    }

    deinit { scratch.remove() }

    var directory: String { scratch.url.path }

    func system(timeout: Duration = .seconds(10)) -> TestPowerSystem {
        var settings = Settings.fromEnvironment(["SLEEPGUARD_TEST_DIR": directory]).settings
        settings.commandTimeout = timeout
        return TestPowerSystem(directory: directory, settings: settings)
    }

    func write(_ name: String, _ content: String) throws {
        try content.write(toFile: scratch.path(name), atomically: true, encoding: .utf8)
    }

    func read(_ name: String) -> String? { try? String(contentsOfFile: scratch.path(name), encoding: .utf8) }

    @Test func flagFilesAreTheKernelAndTheSavedValue() throws {
        try write("flag-kernel", "1\n")
        try write("flag-saved", "0\n")
        #expect(try system().readFlag() == FlagReading(kernel: true, saved: false))
    }

    @Test func missingSavedFlagMeansNeverSet() throws {
        try write("flag-kernel", "0")
        #expect(try system().readFlag() == FlagReading(kernel: false, saved: false))
    }

    @Test func missingKernelFlagIsUnreadable() throws {
        try write("flag-saved", "0")
        #expect(throws: PowerError.self) { try self.system().readFlag() }
    }

    @Test func flagThatIsNotZeroOrOneIsUnreadable() throws {
        try write("flag-kernel", "yes")
        #expect(throws: PowerError.self) { try self.system().readFlag() }
    }

    @Test(arguments: [
        ("64 discharging", Battery(percent: 64, state: .discharging)),
        ("80 charging\n", Battery(percent: 80, state: .charging)),
        ("100 charged", Battery(percent: 100, state: .charged)),
        ("99 finishing", Battery(percent: 99, state: .finishingCharge)),
        ("30 ac", Battery(percent: 30, state: .acAttached)),
    ])
    func batteryFileNamesThePercentAndTheState(_ row: (text: String, battery: Battery)) throws {
        try write("battery", row.text)
        #expect(try system().readBattery() == row.battery)
    }

    @Test(arguments: ["sixty discharging", "64", "64 flying", "", "-5 discharging", "140 discharging"])
    func malformedBatteryIsUnreadable(_ text: String) throws {
        try write("battery", text)
        #expect(throws: PowerError.self) { try self.system().readBattery() }
    }

    @Test func missingBatteryFileIsUnreadable() {
        #expect(throws: PowerError.self) { try self.system().readBattery() }
    }

    @Test(arguments: [("closed", LidState.closed), ("open\n", .open), ("ajar", .unknown)])
    func lidFileIsTheLidState(_ row: (text: String, lid: LidState)) throws {
        try write("lid", row.text)
        #expect(system().readLid() == row.lid)
    }

    @Test func missingLidFileIsUnknown() {
        #expect(system().readLid() == .unknown)
    }

    @Test func setFlagRunsPmsetAndBothFlagFilesFollow() async throws {
        try MockPMSet.install(in: directory)
        try write("flag-kernel", "0")
        try write("flag-saved", "0")
        try await system().setFlag(true)
        #expect(read("calls.log") == "disablesleep 1\n")
        #expect(try system().readFlag() == FlagReading(kernel: true, saved: true))
    }

    @Test func sleepNowRunsPmsetSleepnow() async throws {
        try MockPMSet.install(in: directory)
        try await system().sleepNow()
        #expect(read("calls.log") == "sleepnow\n")
    }

    @Test func ignoredWriteIsLoggedButChangesNothing() async throws {
        try MockPMSet.install(in: directory)
        try write("flag-kernel", "0")
        try write("flag-saved", "0")
        try write("ignore-set", "1")
        try await system().setFlag(true)
        #expect(read("calls.log") == "disablesleep 1\n")
        #expect(try system().readFlag() == FlagReading(kernel: false, saved: false))
    }

    /// The process test `laggingKernelIsStillVerified` relies on this: the saved value changes at
    /// once, the kernel value only later. The lag is long, so the in-between state is still there to
    /// see on a loaded machine.
    @Test func kernelFileFollowsAfterTheLag() async throws {
        try MockPMSet.install(in: directory)
        try write("flag-kernel", "0")
        try write("flag-saved", "0")
        try write("kernel-lag", "1.5")
        try await system().setFlag(true)
        let right = try system().readFlag()
        #expect(right == FlagReading(kernel: false, saved: true))
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while try !system().readFlag().kernel, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let later = try system().readFlag()
        #expect(later == FlagReading(kernel: true, saved: true))
    }

    /// The process test `secondSignalDuringASlowRestoreDoesNotStopIt` relies on this: the write is
    /// held, so a second signal can land during the restore.
    @Test func setDelayHoldsTheWrite() async throws {
        try MockPMSet.install(in: directory)
        try write("set-delay", "0.3")
        let start = ContinuousClock.now
        try await system().setFlag(true)
        #expect(start.duration(to: .now) >= .milliseconds(300))
    }

    @Test func pmsetExitingNonZeroIsACommandFailureWithItsOutput() async throws {
        try MockPMSet.installScript("#!/bin/sh\necho boom >&2\nexit 3\n", as: "pmset", in: directory)
        do {
            try await system().setFlag(true)
            Issue.record("expected a command failure")
        } catch PowerError.commandFailed(let command, let status, let output) {
            #expect(command == "\(scratch.path("pmset")) -a disablesleep 1")
            #expect(status == 3)
            #expect(output == "boom\n")
        }
    }

    @Test func pmsetThatHangsIsATimeout() async throws {
        try MockPMSet.installScript("#!/bin/sh\nsleep 5\n", as: "pmset", in: directory)
        let expected = PowerError.timeout(command: "\(scratch.path("pmset")) sleepnow")
        await #expect(throws: expected) { try await self.system(timeout: .milliseconds(200)).sleepNow() }
    }

    @Test func pmsetThatCannotBeStartedSaysWhy() async throws {
        let command = "\(scratch.path("pmset")) -a disablesleep 1"  // No mock is installed.
        let expected = PowerError.launchFailed(command: command, reason: "No such file or directory")
        await #expect(throws: expected) { try await self.system().setFlag(true) }
    }

    /// A file that exists but cannot be read is unreadable, never "missing".
    @Test func savedFlagThatCannotBeReadIsUnreadable() throws {
        try write("flag-kernel", "0")
        try FileManager.default.createDirectory(atPath: scratch.path("flag-saved"), withIntermediateDirectories: false)
        #expect(throws: PowerError.unreadable(what: "saved SleepDisabled", detail: "Is a directory")) {
            try self.system().readFlag()
        }
    }

    /// A FIFO with no writer would hold the open for ever, so the file is opened non-blocking and
    /// then rejected. The watchdog opens the other end after 2 s, so a regression fails here on the
    /// elapsed time instead of hanging the whole run.
    @Test func aBatteryFifoIsRejectedWithoutWaitingForAWriter() async throws {
        let path = scratch.path("battery")
        try #require(mkfifo(path, 0o600) == 0)
        let watchdog = Task.detached {
            try? await Task.sleep(for: .seconds(2))
            let writer = open(path, O_WRONLY | O_NONBLOCK)
            if writer >= 0 { close(writer) }
        }
        defer { watchdog.cancel() }
        let start = ContinuousClock.now
        #expect(throws: PowerError.unreadable(what: "battery", detail: "not a regular file")) {
            try self.system().readBattery()
        }
        #expect(start.duration(to: .now) < .seconds(1), "the open must not wait for a writer")
    }

    /// A device might never reach its end, so only regular files are read. Here it is reached
    /// through a symlink, as the production plist could be.
    @Test func aBatteryFileThatIsNotARegularFileIsUnreadable() throws {
        try FileManager.default.createSymbolicLink(atPath: scratch.path("battery"), withDestinationPath: "/dev/null")
        #expect(throws: PowerError.unreadable(what: "battery", detail: "not a regular file")) {
            try self.system().readBattery()
        }
    }

    @Test func batteryFileThatCannotBeReadSaysWhy() throws {
        try FileManager.default.createDirectory(atPath: scratch.path("battery"), withIntermediateDirectories: false)
        #expect(throws: PowerError.unreadable(what: "battery", detail: "Is a directory")) {
            try self.system().readBattery()
        }
    }
}
