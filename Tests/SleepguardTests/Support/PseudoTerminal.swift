// Author: Yaroslav Stanislavyk
import Darwin

struct PseudoTerminalError: Error, CustomStringConvertible {
    let operation: String
    let code: Int32

    var description: String { "pseudo-terminal \(operation): \(String(cString: strerror(code)))" }
}

/// A pseudo-terminal for the terminal tests: a program writes to `slavePath`, and `master` is the
/// side a terminal app reads. The master is non-blocking, so reading never hangs a test.
final class PseudoTerminal {
    let master: Int32
    let slavePath: String
    /// Held open for this terminal's lifetime: a pty forgets its settings when the last slave
    /// descriptor closes, and the next open starts from the defaults again.
    private let slave: Int32

    init() throws {
        let master = posix_openpt(O_RDWR | O_NOCTTY)
        guard master >= 0 else { throw PseudoTerminalError(operation: "posix_openpt", code: errno) }
        var name = [CChar](repeating: 0, count: 128)
        guard grantpt(master) == 0, unlockpt(master) == 0, ptsname_r(master, &name, name.count) == 0 else {
            let code = errno
            close(master)
            throw PseudoTerminalError(operation: "setup", code: code)
        }
        self.master = master
        slavePath = String(decoding: name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        _ = fcntl(master, F_SETFL, fcntl(master, F_GETFL) | O_NONBLOCK)
        _ = fcntl(master, F_SETFD, FD_CLOEXEC)
        // No output processing, so a test reads exactly the bytes the program wrote.
        slave = open(slavePath, O_RDWR | O_NOCTTY)
        if slave >= 0 {
            _ = fcntl(slave, F_SETFD, FD_CLOEXEC)
            var attributes = termios()
            if tcgetattr(slave, &attributes) == 0 {
                attributes.c_oflag &= ~tcflag_t(OPOST)
                tcsetattr(slave, TCSANOW, &attributes)
            }
        }
    }

    deinit {
        if slave >= 0 { close(slave) }
        close(master)
    }

    /// Fills the terminal's output queue until writes would block, as when the user presses Ctrl+S.
    /// Nobody reads the master until `readAvailable` is called.
    func stall() throws {
        let slave = open(slavePath, O_WRONLY | O_NONBLOCK | O_NOCTTY)
        guard slave >= 0 else { throw PseudoTerminalError(operation: "open", code: errno) }
        defer { close(slave) }
        let junk = [UInt8](repeating: UInt8(ascii: "."), count: 1024)
        while write(slave, junk, junk.count) > 0 {}
    }

    /// Everything the terminal holds for its reader right now.
    func readAvailable() -> [UInt8] {
        var bytes: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = read(master, &chunk, chunk.count)
            guard count > 0 else { return bytes }
            bytes.append(contentsOf: chunk[..<count])
        }
    }
}
