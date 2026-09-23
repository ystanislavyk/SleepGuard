// Author: Yaroslav Stanislavyk
import Darwin

/// One run's lifecycle: startup, the periodic check, and cleanup. It owns all mutable
/// state and handles one event at a time on the main actor.
@MainActor public final class Guard {
    /// Facts about the process, injected so tests can drive the guard without a real system.
    public struct Environment {
        public var isRoot: Bool
        public var multiplexer: String?
        public var argv0: String
        public var pid: Int32
        public var now: @MainActor () -> ContinuousClock.Instant
        /// The first stop signal that has arrived, if any. Startup checks it before and after
        /// arming, because a stop requested during startup must win.
        public var stopRequested: @MainActor () -> Int32?

        public init(
            isRoot: Bool,
            multiplexer: String?,
            argv0: String,
            pid: Int32,
            now: @escaping @MainActor () -> ContinuousClock.Instant = { .now },
            stopRequested: @escaping @MainActor () -> Int32? = { nil }
        ) {
            self.isRoot = isRoot
            self.multiplexer = multiplexer
            self.argv0 = argv0
            self.pid = pid
            self.now = now
            self.stopRequested = stopRequested
        }
    }

    enum StopReason {
        case signal(Int32)
        case floor(Battery)
        case error(String)
    }

    static let stuckFlagWarning =
        "WARNING: SleepDisabled=1, the Mac will not sleep with the lid closed "
        + "(if sleepguard is not running: sudo pmset -a disablesleep 0)"

    private let settings: Settings
    private let power: any PowerSystem
    private let output: any Output
    private let environment: Environment
    private let installSignals: @MainActor () -> Void

    /// The value to restore at exit: the flag as read under the lock, or a dead run's value.
    private var original = false
    private var lock: StateLock?
    /// Whether the state file's record came from a dead run. Leaving without having touched the
    /// flag keeps such a record: it is the only way back to the original value.
    private var inheritedRecord = false
    /// A dead run left the flag at 1 and the original is 0. Leaving without touching the flag
    /// must then say so, as a refusal would.
    private var deadRunLeftFlagAtOne = false
    /// Set just before the arm write: from then on, stopping must restore.
    private var touched = false
    /// The arm write while it is in flight. A stop that begins meanwhile waits for it, so its
    /// restore can never land before the arm write does.
    private var armWrite: Task<Result<Void, any Error>, Never>?

    // Running state, valid once armed.
    private var armedAt = ContinuousClock.now
    private var nextCheck = ContinuousClock.now
    private var nextHeartbeat = ContinuousClock.now
    private var tickCount = 0
    private var lastBattery = Battery(percent: 0, state: .unknown)
    /// Whether the flag last read as 1 in both places.
    private var guarding = true
    /// The cleanup, once begun. Every later or overlapping stop awaits it.
    private var stopping: Task<Int32, Never>?

    public init(
        settings: Settings,
        power: any PowerSystem,
        output: any Output,
        environment: Environment,
        installSignals: @escaping @MainActor () -> Void
    ) {
        self.settings = settings
        self.power = power
        self.output = output
        self.environment = environment
        self.installSignals = installSignals
    }

    /// Returns nil once armed; otherwise the exit code.
    public func start() async -> Int32? {
        if let stopping { return await stopping.value }  // Stopped already: never arm afterwards.
        guard environment.isRoot else { return refuse("root required: sudo \(environment.argv0)") }
        if let multiplexer = environment.multiplexer {
            output.log(
                "note: running inside \(multiplexer), closing the window will NOT stop sleepguard "
                    + "(stop with Ctrl+C here or sudo kill \(environment.pid))")
        }

        let flag: FlagReading
        do { flag = try power.readFlag() } catch { return refuse(describe(error)) }
        guard flag.isConsistent else { return refuse(Self.inconsistency(flag)) }

        let battery: Battery
        do { battery = try power.readBattery() } catch { return refuse(describe(error), flag: flag) }
        guard !Rules.shouldStop(battery, floor: settings.batteryFloor) else {
            return refuse(
                "battery \(battery.percent)% (\(battery.state.word)) <= \(settings.batteryFloor)%, not starting",
                flag: flag)
        }

        installSignals()
        if let code = lockAndRecord(flag: flag) { return code }

        // A stop requested during startup wins: before the write nothing gets touched, and after
        // it the armed line is never printed.
        if let signal = environment.stopRequested() { return await stop(.signal(signal)) }
        touched = true
        let write = Task { () -> Result<Void, any Error> in
            do {
                try await power.setFlag(true)
                return .success(())
            } catch {
                return .failure(error)
            }
        }
        armWrite = write
        let written = await write.value
        armWrite = nil
        // A stop that began during the write is restoring, or has restored: its exit code stands.
        if let stopping { return await stopping.value }
        if case .failure(let error) = written { return await stop(.error(describe(error))) }
        let armed = await readBack(expecting: true)
        guard armed.confirmed else {
            return await stop(.error("SleepDisabled did not turn on (\(Self.seen(armed.last)))"))
        }
        if let stopping { return await stopping.value }
        if let signal = environment.stopRequested() { return await stop(.signal(signal)) }

        let prefix = settings.testMode ? "[TEST] " : ""
        output.log(
            "\(prefix)SleepDisabled=1 (was \(original ? 1 : 0)). Safe to close the lid. "
                + "Floor \(settings.batteryFloor)%. Battery \(battery.percent)%, \(battery.state.word). "
                + "Ctrl+C to stop.")
        let now = environment.now()
        armedAt = now
        nextCheck = now.advanced(by: settings.checkInterval)
        nextHeartbeat = now.advanced(by: settings.heartbeatInterval)
        lastBattery = battery
        drawStatus()
        return nil
    }

    /// Returns nil to keep running; otherwise the exit code.
    public func handle(_ event: Event) async -> Int32? {
        if let stopping { return await stopping.value }
        switch event {
        case .signal(let number):
            return await stop(.signal(number))
        case .tick:
            tickCount += 1
            let now = environment.now()
            if now >= nextCheck {
                nextCheck = now.advanced(by: settings.checkInterval)
                if let code = await check(now: now) { return code }
            }
            drawStatus()
            return nil
        }
    }

    /// Stops with an error from outside the event loop: `main` calls it if the event stream ever
    /// ends. After a stop it returns that stop's exit code.
    public func fail(_ detail: String) async -> Int32 {
        await stop(.error(detail))
    }

    /// Locks the state file, reads the flag again now that the lock is held, and records the
    /// original. Returns an exit code when startup must refuse.
    private func lockAndRecord(flag: FlagReading) -> Int32? {
        let acquisition: StateAcquisition
        do {
            acquisition = try StateFile.acquire(at: settings.stateFilePath)
        } catch StateFileError.heldByOtherInstance(let pid) {
            // The running instance explains a flag at 1, so there is no stuck-flag warning.
            return refuse(pid.map { "already running (pid \($0))" } ?? "already running")
        } catch {
            return refuse(describe(error), flag: flag)
        }
        let record: StateRecord?
        switch acquisition {
        case .fresh(let acquired):
            lock = acquired
            record = nil
        case .stale(let acquired, let found):
            lock = acquired
            record = found
            inheritedRecord = true
        }

        // The instance this one replaces may have restored the flag since the first read. If this
        // read fails, the first one is the best there is for the stuck-flag warning.
        let current: FlagReading
        do { current = try power.readFlag() } catch { return abandonLock(describe(error), flag: flag) }
        guard current.isConsistent else { return abandonLock(Self.inconsistency(current)) }
        if let record {
            // A flag already back at 0 was fixed by the user or a reboot, and must stay 0.
            original = current.kernel && record.original
            deadRunLeftFlagAtOne = current.kernel && !original
            output.log(
                "previous run (pid \(record.pid)) did not exit cleanly, "
                    + "will restore SleepDisabled=\(original ? 1 : 0) on exit")
        } else {
            original = current.kernel
        }
        do {
            try lock?.write(StateRecord(pid: environment.pid, original: original))
        } catch {
            return abandonLock(describe(error), flag: current)
        }
        return nil
    }

    /// Refuses once the lock is held: releases it, keeping a dead run's record.
    private func abandonLock(_ message: String, flag: FlagReading? = nil) -> Int32 {
        lock?.release(clearing: !inheritedRecord)
        lock = nil
        return refuse(message, flag: flag)
    }

    /// Logs why startup refuses, plus the stuck-flag warning when the flag reads 1.
    private func refuse(_ message: String, flag: FlagReading? = nil) -> Int32 {
        output.log(message)
        if flag?.matches(true) == true { output.log(Self.stuckFlagWarning) }
        return 1
    }

    private static func inconsistency(_ flag: FlagReading) -> String {
        "SleepDisabled is inconsistent: \(seen(flag)) (fix: sudo pmset -a disablesleep 0)"
    }

    /// What a reading showed, for the log: `kernel=1, saved=0`, so a failure names the place that
    /// did not follow.
    private static func seen(_ reading: FlagReading?) -> String {
        guard let reading else { return "flag unreadable" }
        return "kernel=\(reading.kernel ? 1 : 0), saved=\(reading.saved ? 1 : 0)"
    }

    /// Returns an exit code when the check decided to stop.
    private func check(now: ContinuousClock.Instant) async -> Int32? {
        let battery: Battery
        do { battery = try power.readBattery() } catch { return await stop(.error(describe(error))) }
        if Rules.shouldStop(battery, floor: settings.batteryFloor) { return await stop(.floor(battery)) }

        let flag: FlagReading
        do { flag = try power.readFlag() } catch { return await stop(.error(describe(error))) }
        let nowGuarding = flag.matches(true)
        if nowGuarding != guarding {
            guarding = nowGuarding
            output.log(
                nowGuarding
                    ? "SleepDisabled is 1 again"
                    : "WARNING: SleepDisabled=0 was changed externally, the Mac may sleep")
        }

        for event in Rules.batteryEvents(previous: lastBattery, current: battery, zone: settings.warningZone) {
            output.log(message(for: event))
        }
        lastBattery = battery

        if !output.owlEnabled && now >= nextHeartbeat {
            nextHeartbeat = now.advanced(by: settings.heartbeatInterval)
            let uptime = Owl.uptime(armedAt.duration(to: now))
            output.log("running for \(uptime), \(battery.percent)% \(battery.state.word)")
        }
        return nil
    }

    /// The first call begins the cleanup; every later or overlapping call awaits that
    /// same cleanup and returns its exit code, so the restore never runs twice.
    private func stop(_ reason: StopReason) async -> Int32 {
        if let stopping { return await stopping.value }
        let cleanup = Task { await cleanUp(reason) }
        stopping = cleanup
        return await cleanup.value
    }

    private func cleanUp(_ reason: StopReason) async -> Int32 {
        var code: Int32
        switch reason {
        case .signal(let number):
            output.log("received \(Events.signalName(number)), exiting")
            code = 0  // Stopping is the normal end of a run. The line above says which signal.
        case .floor(let battery):
            output.log("battery \(battery.percent)% (\(battery.state.word)) <= \(settings.batteryFloor)%, exiting")
            code = 0
        case .error(let detail):
            output.log("error: \(detail), exiting")
            code = 1
        }

        // An arm write still in flight must land before the restore, or it would undo it.
        if let armWrite { _ = await armWrite.value }
        let value = original ? 1 : 0
        let summary: String
        var forceSleep = false
        if !touched {
            lock?.release(clearing: !inheritedRecord)
            summary = "exiting"
            if deadRunLeftFlagAtOne {
                // The flag stays at 1 while the original is 0: no clean stop, as for a refusal.
                output.log(Self.stuckFlagWarning)
                code = 1
            }
        } else if await restore() {
            lock?.release(clearing: true)
            summary = "restored SleepDisabled=\(value)"
            if case .floor = reason, !original { forceSleep = lidIsClosed() }
        } else {
            lock?.release(clearing: false)  // Keep the record: the next start restores from it.
            code = 1
            summary = "SleepDisabled NOT restored (run: sudo pmset -a disablesleep \(value))"
        }
        lock = nil

        // The owl's last word comes before sleepnow, so the terminal is complete when the Mac sleeps.
        output.finish("\(Owl.sleepingFrame)  \(summary)")
        if forceSleep {
            do {
                try await power.sleepNow()
            } catch {
                output.log("could not put the Mac to sleep: \(describe(error))")
            }
        }
        return code
    }

    /// At the floor, a Mac whose lid is already closed would otherwise stay awake and drain.
    private func lidIsClosed() -> Bool {
        switch power.readLid() {
        case .closed:
            output.log("lid is closed, putting the Mac to sleep")
            return true
        case .unknown:
            output.log("lid state unreadable, not forcing sleep")
            return false
        case .open:
            return false
        }
    }

    /// Up to `restoreAttempts` attempts, `restoreRetryDelay` apart, each verified by reading back.
    private func restore() async -> Bool {
        let value = original ? 1 : 0
        let attempts = max(1, settings.restoreAttempts)
        var last: FlagReading?
        for attempt in 1...attempts {
            if attempt > 1 { try? await Task.sleep(for: settings.restoreRetryDelay) }
            do {
                try await power.setFlag(original)
            } catch {
                // pmset may have applied the value anyway: the read-back below decides.
                output.log("attempt \(attempt): \(describe(error))")
            }
            let restored = await readBack(expecting: original)
            if restored.confirmed {
                output.log("restored: SleepDisabled=\(value)")
                return true
            }
            last = restored.last
        }
        output.log(
            "ERROR: could not restore SleepDisabled=\(value) after \(attempts) attempts "
                + "(\(Self.seen(last)); run: sudo pmset -a disablesleep \(value))")
        return false
    }

    /// Polls both places until they show `value`. Counts polls rather than reading a
    /// clock, so an injected test clock cannot make it wait forever. `last` is what the final poll
    /// read, for the log when they never did: nil when that read failed.
    private func readBack(expecting value: Bool) async -> (confirmed: Bool, last: FlagReading?) {
        let polls = max(1, Int(settings.readBackTimeout / settings.readBackPoll))
        var last: FlagReading?
        for poll in 0...polls {
            last = try? power.readFlag()
            if let last, last.matches(value) { return (true, last) }
            if poll < polls { try? await Task.sleep(for: settings.readBackPoll) }
        }
        return (false, last)
    }

    private func drawStatus() {
        guard output.owlEnabled else { return }
        let mood = Owl.mood(battery: lastBattery, guarding: guarding, zone: settings.warningZone)
        let uptime = armedAt.duration(to: environment.now())
        output.status(
            Owl.line(mood: mood, tick: tickCount, battery: lastBattery, uptime: uptime, floor: settings.batteryFloor))
    }

    private func message(for event: BatteryEvent) -> String {
        switch event {
        case .stateChanged(let from, let to, let percent):
            "battery: \(from.word) -> \(to.word), \(percent)%"
        case .step(let percent, let state):
            "battery \(percent)%, \(state.word)"
        case .enteredWarningZone(let percent):
            "battery \(percent)%, will stop at \(settings.batteryFloor)%"
        }
    }

    private func describe(_ error: any Error) -> String {
        switch error {
        case let error as PowerError:
            return error.message
        case StateFileError.corrupt(let path):
            return "state file is corrupt: \(path) (check pmset -g, then delete the file)"
        case StateFileError.io(let operation, let number):
            let reason = String(cString: strerror(number))
            return "state file error \(settings.stateFilePath): \(operation): \(reason)"
        default:
            return "\(error)"
        }
    }
}
