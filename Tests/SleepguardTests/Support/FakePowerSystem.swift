// Author: Yaroslav Stanislavyk
@testable import SleepguardCore

/// An in-memory machine for `Guard` tests. It keeps state like the real one: a write changes what
/// later reads report. Mutations are recorded in `calls`; reads are only counted.
@MainActor final class FakePowerSystem: PowerSystem {
    var kernel = false
    var saved = false
    var flagError: PowerError?
    /// Returned by the next `readFlag` calls, one each, ahead of the live values: what the flag
    /// read a moment ago, e.g. just before another instance restored it.
    var scriptedFlagReads: [FlagReading] = []
    var battery = Battery(percent: 80, state: .charging)
    var batteryError: PowerError?
    var lid: LidState = .open
    /// Writes of these values are accepted but change nothing: a write that "does not take".
    var ignoredWrites: Set<Bool> = []
    /// Ignore only the first N writes of a value, for "succeeds on a later attempt".
    var ignoreFirstWrites: [Bool: Int] = [:]
    /// Writes of these values fail as if `pmset` exited non-zero, and change nothing.
    var failingWrites: [Bool: PowerError] = [:]
    /// Writes of these values take effect and then fail anyway: `pmset` reporting an error late.
    var failingAfterApplyWrites: [Bool: PowerError] = [:]
    /// After a write the kernel keeps its old value for this many further `readFlag` calls.
    var kernelLagReads = 0
    var sleepNowError: PowerError?
    /// Runs at the start of every `setFlag`, e.g. to deliver a stop signal while a write is in flight.
    var onSetFlag: ((Bool) -> Void)?
    /// Writes of these values take this long before they apply, like a slow `pmset`.
    var writeDelays: [Bool: Duration] = [:]
    /// Runs when `sleepNow` is called, e.g. to see what the output had shown by then.
    var onSleepNow: (() -> Void)?

    private(set) var calls: [String] = []
    /// When each `setFlag` ran, in order.
    private(set) var writeTimes: [(value: Bool, at: ContinuousClock.Instant)] = []
    private(set) var flagReads = 0
    private(set) var batteryReads = 0
    private(set) var lidReads = 0
    private var pendingKernel: (value: Bool, readsLeft: Int)?

    func readFlag() throws -> FlagReading {
        flagReads += 1
        if !scriptedFlagReads.isEmpty { return scriptedFlagReads.removeFirst() }
        if let flagError { throw flagError }
        if let pending = pendingKernel {
            if pending.readsLeft > 0 {
                pendingKernel = (pending.value, pending.readsLeft - 1)
            } else {
                kernel = pending.value
                pendingKernel = nil
            }
        }
        return FlagReading(kernel: kernel, saved: saved)
    }

    func readBattery() throws -> Battery {
        batteryReads += 1
        if let batteryError { throw batteryError }
        return battery
    }

    func readLid() -> LidState {
        lidReads += 1
        return lid
    }

    func setFlag(_ value: Bool) async throws {
        calls.append("setFlag(\(value))")
        writeTimes.append((value, .now))
        onSetFlag?(value)
        if let delay = writeDelays[value] { try? await Task.sleep(for: delay) }
        if let error = failingWrites[value] { throw error }
        if let remaining = ignoreFirstWrites[value], remaining > 0 {
            ignoreFirstWrites[value] = remaining - 1
            return
        }
        if ignoredWrites.contains(value) { return }
        saved = value
        if kernelLagReads > 0 {
            pendingKernel = (value, kernelLagReads)
        } else {
            kernel = value
        }
        if let error = failingAfterApplyWrites[value] { throw error }
    }

    func sleepNow() async throws {
        calls.append("sleepNow")
        onSleepNow?()
        if let sleepNowError { throw sleepNowError }
    }
}
