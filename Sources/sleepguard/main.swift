// Author: Yaroslav Stanislavyk
// sleepguard: keeps a MacBook awake with the lid closed while it runs.
// Build as yourself with `swift build -c release`; run with `sudo .build/release/sleepguard`.
import Darwin
import Foundation
import SleepguardCore

// Process preparation, before anything else.
TerminalOutput.reopenClosedStandardDescriptors()
Events.prepareDispositions()

let environment = ProcessInfo.processInfo.environment
let (settings, testDirectory) = Settings.fromEnvironment(environment)
let owl = settings.forceOwl || TerminalOutput.shouldAnimate(isTTY: isatty(STDOUT_FILENO) == 1, environment: environment)
let output = TerminalOutput.forDescriptor(STDOUT_FILENO, owl: owl)
// Every launch starts on a clean window, refusals included.
output.clear()

/// Gives queued output about a second to reach a stalled terminal, then exits.
@MainActor func exitAfterDraining(_ code: Int32) -> Never {
    output.drain(within: .seconds(1))
    exit(code)
}

if testDirectory != nil && !Settings.testHookAllowed(euid: geteuid(), uid: getuid(), egid: getegid(), gid: getgid()) {
    output.log("SLEEPGUARD_TEST_DIR is set while running as root, refusing")
    exitAfterDraining(1)
}

let power: any PowerSystem =
    if let testDirectory {
        TestPowerSystem(directory: testDirectory, settings: settings)
    } else {
        MacPowerSystem(settings: settings)
    }
let tick = settings.tick(owl: owl)
let stopRequest = StopRequest()
var events: AsyncStream<Event>?

let sleepGuard = Guard(
    settings: settings,
    power: power,
    output: output,
    environment: Guard.Environment(
        isRoot: settings.testMode || Ancestry.isRoot,
        multiplexer: Ancestry.multiplexer(from: getppid()),
        argv0: CommandLine.arguments.first ?? "sleepguard",
        pid: getpid(),
        stopRequested: { stopRequest.signal }),
    // Startup calls this before it changes anything; from then on, stop signals are events.
    installSignals: { events = Events.start(tick: tick, stopRequest: stopRequest) })

if let code = await sleepGuard.start() { exitAfterDraining(code) }
if let stream = events {
    for await event in stream {
        if let code = await sleepGuard.handle(event) { exitAfterDraining(code) }
    }
}
// The stream never ends while the guard runs. If it did, the guard would still stop properly.
exitAfterDraining(await sleepGuard.fail("event stream ended"))
