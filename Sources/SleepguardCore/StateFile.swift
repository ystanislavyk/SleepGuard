// Author: Yaroslav Stanislavyk
import Darwin

/// What the state file records about the running instance.
public struct StateRecord: Sendable, Equatable {
    public let pid: Int32
    /// The `SleepDisabled` value to restore at exit.
    public let original: Bool

    public init(pid: Int32, original: Bool) {
        self.pid = pid
        self.original = original
    }
}

public enum StateFileError: Error, Equatable, Sendable {
    /// Another live instance holds the lock. `pid` comes from its record, when readable.
    case heldByOtherInstance(pid: Int32?)
    /// The file holds something other than a valid record. It is left untouched.
    case corrupt(path: String)
    case io(operation: String, errno: Int32)
}

/// An open, locked state file. The lock lives as long as the descriptor stays open, and the kernel
/// drops it when the process dies for any reason, including SIGKILL.
public final class StateLock {
    public let path: String
    private var descriptor: Int32

    init(path: String, descriptor: Int32) {
        self.path = path
        self.descriptor = descriptor
    }

    /// Replaces the contents with `record` and forces them to the disk itself: the record must
    /// survive a power loss, because it is the only way back to the original value. The new bytes
    /// go over the old ones before the file is trimmed, so it is never empty in between. A failed
    /// rewrite (a full disk) leaves the old record, which in the stale case holds the same original.
    public func write(_ record: StateRecord) throws {
        guard descriptor >= 0 else { throw StateFileError.io(operation: "write", errno: EBADF) }
        let bytes = Array(StateFile.format(record).utf8)
        let written = bytes.withUnsafeBytes { pwrite(descriptor, $0.baseAddress, $0.count, 0) }
        guard written == bytes.count else { throw StateFileError.io(operation: "pwrite", errno: errno) }
        guard ftruncate(descriptor, off_t(bytes.count)) == 0 else {
            throw StateFileError.io(operation: "ftruncate", errno: errno)
        }
        guard Self.flush(descriptor) else { throw StateFileError.io(operation: "fsync", errno: errno) }
    }

    /// Closes the file, which releases the lock. With `clearing` the record is emptied first. The
    /// file itself is never deleted, so every instance always locks the same file. Without
    /// `clearing` the record stays for the next start. A second call does nothing.
    public func release(clearing: Bool) {
        guard descriptor >= 0 else { return }
        if clearing, ftruncate(descriptor, 0) == 0 { _ = Self.flush(descriptor) }
        close(descriptor)
        descriptor = -1
    }

    /// A lock dropped without `release` is still freed, and keeps its record.
    deinit {
        if descriptor >= 0 { close(descriptor) }
    }

    /// Plain `fsync` does not flush the drive's own cache on macOS; `F_FULLFSYNC` does.
    private static func flush(_ descriptor: Int32) -> Bool {
        fcntl(descriptor, F_FULLFSYNC) == 0 || fsync(descriptor) == 0
    }
}

public enum StateAcquisition {
    case fresh(StateLock)
    /// The lock was free but a record was present: its writer died without cleaning up.
    case stale(StateLock, StateRecord)
}

public enum StateFile {
    /// Opens the state file at `path` (creating it, never following a symlink, closed on exec), then
    /// takes the lock without waiting.
    public static func acquire(at path: String) throws -> StateAcquisition {
        let descriptor = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else { throw StateFileError.io(operation: "open", errno: errno) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let error = errno
            let holder = parse(contents(of: descriptor))?.pid
            close(descriptor)
            if error == EWOULDBLOCK { throw StateFileError.heldByOtherInstance(pid: holder) }
            throw StateFileError.io(operation: "flock", errno: error)
        }
        let text = contents(of: descriptor)
        if text.isEmpty { return .fresh(StateLock(path: path, descriptor: descriptor)) }
        guard let record = parse(text) else {
            close(descriptor)
            throw StateFileError.corrupt(path: path)
        }
        return .stale(StateLock(path: path, descriptor: descriptor), record)
    }

    /// Accepts only a complete record: `pid=<positive Int32>` and `original=<0|1>`.
    /// Unknown lines are ignored.
    public static func parse(_ text: String) -> StateRecord? {
        var pid: Int32?
        var original: Bool?
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            switch parts[0] {
            case "pid":
                pid = Int32(parts[1])
            case "original":
                switch parts[1] {
                case "0": original = false
                case "1": original = true
                default: return nil
                }
            default:
                continue
            }
        }
        guard let pid, pid > 0, let original else { return nil }
        return StateRecord(pid: pid, original: original)
    }

    public static func format(_ record: StateRecord) -> String {
        "pid=\(record.pid)\noriginal=\(record.original ? 1 : 0)\n"
    }

    /// The file's text, read from offset 0. Capped: a real record is about 25 bytes, and anything
    /// larger is corrupt anyway.
    private static func contents(of descriptor: Int32) -> String {
        var bytes: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 512)
        while bytes.count <= 4096 {
            let count = pread(descriptor, &chunk, chunk.count, off_t(bytes.count))
            if count > 0 {
                bytes.append(contentsOf: chunk[..<count])
            } else if count == -1 && errno == EINTR {
                continue
            } else {
                break
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}
