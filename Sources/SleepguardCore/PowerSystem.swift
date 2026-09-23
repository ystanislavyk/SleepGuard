// Author: Yaroslav Stanislavyk
import Foundation

/// Failures talking to the power system.
public enum PowerError: Error, Equatable, Sendable {
    /// A value could not be read, or made no sense. `what` names it in the log.
    case unreadable(what: String, detail: String)
    /// `pmset` (or the test mock) exited with a non-zero status.
    case commandFailed(command: String, status: Int32, output: String)
    /// `pmset` could not be started at all.
    case launchFailed(command: String, reason: String)
    /// `pmset` did not finish within `Settings.commandTimeout`.
    case timeout(command: String)
}

extension PowerError {
    /// The error as the log says it.
    public var message: String {
        switch self {
        case .unreadable(let what, let detail): "cannot read \(what): \(Self.shown(detail))"
        case .commandFailed(let command, let status, let output):
            "\(command) exited with status \(status): \(Self.shown(output))"
        case .launchFailed(let command, let reason): "could not run \(command): \(Self.shown(reason))"
        case .timeout(let command): "\(command) did not finish in time"
        }
    }

    /// Outside text as the log shows it: trimmed, anything but printable ASCII
    /// replaced by `?`, and cut to 200 characters, so it can neither add lines nor send escape
    /// sequences to the terminal.
    static func shown(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let printable = trimmed.unicodeScalars.map { (0x20...0x7E).contains($0.value) ? Character($0) : "?" }
        return String(printable.prefix(200))
    }
}

/// `SleepDisabled` as seen in the two places it lives.
public struct FlagReading: Sendable, Equatable {
    /// What the kernel uses right now (`IOPMrootDomain`).
    public let kernel: Bool
    /// What `pmset -g` shows and what persists (the power-management plist).
    public let saved: Bool

    public init(kernel: Bool, saved: Bool) {
        self.kernel = kernel
        self.saved = saved
    }

    public var isConsistent: Bool { kernel == saved }

    /// A write of `value` has taken effect only when both places show it.
    public func matches(_ value: Bool) -> Bool { kernel == value && saved == value }
}

public enum LidState: Sendable, Equatable { case open, closed, unknown }

/// The seam between the `Guard` and the machine. Main-actor isolated because the
/// `@MainActor` `Guard` is its only user, so implementations need no locking.
@MainActor public protocol PowerSystem {
    func readFlag() throws -> FlagReading
    func readBattery() throws -> Battery
    func readLid() -> LidState
    func setFlag(_ value: Bool) async throws
    func sleepNow() async throws
}

/// The saved `SleepDisabled` value. A missing file, dictionary or key means the
/// value was never written, so sleep is enabled. Anything present but malformed is unreadable:
/// guessing here could make the guard "restore" the wrong value.
public func savedSleepDisabled(fromPlist data: Data?) throws -> Bool {
    let what = "saved SleepDisabled"
    guard let data else { return false }
    let object: Any
    do {
        object = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
    } catch {
        throw PowerError.unreadable(what: what, detail: "not a plist")
    }
    guard let root = object as? [String: Any] else {
        throw PowerError.unreadable(what: what, detail: "unexpected plist structure")
    }
    guard let section = root["SystemPowerSettings"] else { return false }
    guard let settings = section as? [String: Any] else {
        throw PowerError.unreadable(what: what, detail: "SystemPowerSettings is not a dictionary")
    }
    guard let value = settings["SleepDisabled"] else { return false }
    // NSNumber 0/1 and CFBoolean bridge to Bool; anything else is malformed.
    guard let flag = value as? Bool else {
        throw PowerError.unreadable(what: what, detail: "SleepDisabled is not a boolean")
    }
    return flag
}

/// The file's bytes, or nil when it does not exist. Any other failure is unreadable, with the
/// system's reason: a file that is there but cannot be read must never pass for "never written".
/// Only a regular file of at most `limit` bytes is read: a FIFO would block, and a device might
/// never end.
func contentsIfPresent(of path: String, what: String, limit: off_t = 1 << 20) throws -> [UInt8]? {
    let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
    guard descriptor >= 0 else {
        let code = errno
        if code == ENOENT { return nil }
        throw PowerError.unreadable(what: what, detail: String(cString: strerror(code)))
    }
    defer { close(descriptor) }
    var info = stat()
    guard fstat(descriptor, &info) == 0 else {
        throw PowerError.unreadable(what: what, detail: String(cString: strerror(errno)))
    }
    switch info.st_mode & S_IFMT {
    case S_IFREG: break
    case S_IFDIR: throw PowerError.unreadable(what: what, detail: String(cString: strerror(EISDIR)))
    default: throw PowerError.unreadable(what: what, detail: "not a regular file")
    }
    guard info.st_size <= limit else { throw PowerError.unreadable(what: what, detail: "too large") }
    var bytes: [UInt8] = []
    var chunk = [UInt8](repeating: 0, count: 16_384)
    while true {
        let count = read(descriptor, &chunk, chunk.count)
        if count > 0 {
            bytes.append(contentsOf: chunk[..<count])
        } else if count == 0 {
            return bytes
        } else if errno != EINTR {
            throw PowerError.unreadable(what: what, detail: String(cString: strerror(errno)))
        }
    }
}
