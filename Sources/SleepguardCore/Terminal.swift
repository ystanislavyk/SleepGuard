// Author: Yaroslav Stanislavyk
import Darwin

/// Where the guard's output goes. Main-actor isolated: only the `Guard` uses it.
@MainActor public protocol Output: AnyObject {
    var owlEnabled: Bool { get }
    /// A timestamped log line: `HH:MM:SS  message`.
    func log(_ message: String)
    /// The owl's status line. Nothing happens when the owl is off.
    func status(_ line: String)
    /// With the owl on: clear the status line, print `finalLine` if given, show the cursor again.
    /// Runs once; with the owl off it does nothing.
    func finish(_ finalLine: String?)
}

/// The real stdout writer. Every byte goes through `write(2)`: nothing is
/// buffered by stdio, so lines show up at once in `tee` and in tests, and nothing throws when the
/// terminal or the pipe is gone.
///
/// A terminal gets a private non-blocking descriptor, because one that stops taking output
/// (Ctrl+S, a frozen terminal app) must never stall the guard. A frame the terminal takes none of
/// is dropped, and log lines wait in a queue of at most `queueLimit` bytes, oldest dropped first.
/// Pipes and files keep ordinary blocking writes.
public final class TerminalOutput: Output {
    public static let clearLine = "\r\u{1B}[K"
    /// What `clear` sends on a Mac (TERM=xterm-256color): erase the scrollback, cursor home, erase
    /// the screen.
    public static let clearScreen = "\u{1B}[3J\u{1B}[H\u{1B}[2J"
    public static let hideCursor = "\u{1B}[?25l"
    public static let showCursor = "\u{1B}[?25h"
    /// Autowrap off and back on (DECAWM) around every frame: a status line wider than the window is
    /// cut at the edge instead of wrapping into fragments.
    public static let wrapOff = "\u{1B}[?7l"
    public static let wrapOn = "\u{1B}[?7h"
    /// Colours back to the terminal's default (SGR 0).
    public static let resetColour = "\u{1B}[0m"
    /// How many bytes of log lines a stalled terminal can hold back.
    static let queueLimit = 65_536

    /// Output the terminal has not taken yet. Each chunk is a whole unit (a log line with its
    /// redraw, a frame, the final text), so dropping one never leaves half an escape sequence.
    private struct Chunk {
        var bytes: [UInt8]
        /// Log lines may go when the queue is over its limit. Frames, the clear and the final text
        /// never do.
        var droppable: Bool
    }

    public let owlEnabled: Bool
    /// Internal, so a test can prove a terminal really got a private non-blocking descriptor.
    let descriptor: Int32
    /// A non-blocking descriptor belongs to this writer, which closes it.
    let nonBlocking: Bool
    private let timestamp: () -> String
    private var statusLine = ""
    /// True once the first status line is drawn. The cursor is hidden only then, so a run that
    /// refuses to start never touches it.
    private var drawing = false
    private var finished = false
    /// The final line given to `finish`, repeated after a reset if the terminal is still stalled
    /// at exit.
    private var finalText: String?
    private var queue: [Chunk] = []
    /// The bytes of the first chunk already written.
    private var sent = 0

    /// - `nonBlocking`: `fd` is a private non-blocking descriptor for a terminal, and this writer
    ///   takes it over. Leave it false for a blocking descriptor.
    public init(
        fd: Int32 = STDOUT_FILENO,
        owl: Bool,
        nonBlocking: Bool = false,
        timestamp: @escaping () -> String = TerminalOutput.clockTimestamp
    ) {
        descriptor = fd
        owlEnabled = owl
        self.nonBlocking = nonBlocking
        self.timestamp = timestamp
    }

    deinit {
        if nonBlocking { close(descriptor) }
    }

    /// The writer for `fd`, normally stdout. A terminal gets a private non-blocking
    /// descriptor for the same device, opened by name, so the descriptor it shares with the shell
    /// never turns non-blocking. Anything else, or a terminal that cannot be reopened, keeps
    /// blocking writes on `fd`.
    public static func forDescriptor(
        _ fd: Int32, owl: Bool, timestamp: @escaping () -> String = TerminalOutput.clockTimestamp
    ) -> TerminalOutput {
        if isatty(fd) == 1, let path = terminalPath(of: fd) {
            let own = open(path, O_WRONLY | O_NONBLOCK | O_NOCTTY | O_CLOEXEC)
            if own >= 0 { return TerminalOutput(fd: own, owl: owl, nonBlocking: true, timestamp: timestamp) }
        }
        return TerminalOutput(fd: fd, owl: owl, timestamp: timestamp)
    }

    /// Wipes the window and its scrollback, as `clear` does; `main` calls it at launch.
    /// Like the owl it needs a terminal, so pipes and files get nothing. Queued like the final text
    /// and never dropped, so a terminal stalled at launch still starts clean.
    public func clear() {
        guard owlEnabled else { return }
        queue.append(Chunk(bytes: Array(Self.clearScreen.utf8), droppable: false))
        flush()
    }

    public func log(_ message: String) {
        var text = "\(timestamp())  \(message)\n"
        if drawing && !finished { text = Self.clearLine + text + Self.wrapOff + statusLine + Self.wrapOn }
        queue.append(Chunk(bytes: Array(text.utf8), droppable: true))
        trim()
        flush()
    }

    public func status(_ line: String) {
        guard owlEnabled, !finished else { return }
        statusLine = line
        flush()
        guard queue.isEmpty else { return }  // Stalled: no frame. The next one shows the state anyway.
        let frame = (drawing ? "" : Self.hideCursor) + Self.wrapOff + Self.clearLine + line + Self.wrapOn
        queue.append(Chunk(bytes: Array(frame.utf8), droppable: false))
        flush()
        if sent == 0 && !queue.isEmpty {
            queue.removeAll()  // The terminal took none of it: dropped whole, nothing is half-drawn.
        } else {
            drawing = true
        }
    }

    public func finish(_ finalLine: String?) {
        guard owlEnabled, !finished else { return }
        finished = true
        finalText = finalLine
        let text = finalLine.map { $0 + "\n" } ?? ""
        let ending = drawing ? Self.clearLine + text + Self.showCursor : text
        if !ending.isEmpty { queue.append(Chunk(bytes: Array(ending.utf8), droppable: false)) }
        flush()
    }

    /// Gives queued output up to `limit` to reach a terminal that has stopped taking it.
    /// `main` calls it before exiting. A blocking writer never has anything queued.
    public func drain(within limit: Duration) {
        let deadline = ContinuousClock.now.advanced(by: limit)
        flush()
        while !queue.isEmpty {
            let left = ContinuousClock.now.duration(to: deadline)
            guard left > .zero else {
                abandon()
                return
            }
            var ready = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
            _ = poll(&ready, 1, Int32(min(1000, max(1, (left / .milliseconds(1)).rounded(.up)))))
            let before = queuedBytes
            flush()
            if queuedBytes == before { usleep(10_000) }  // Writable by poll's account, yet nothing taken.
        }
    }

    /// How much output is waiting for the terminal.
    var queuedBytes: Int { queue.reduce(0) { $0 + $1.bytes.count } - sent }

    /// The owl animates only on a real terminal that understands escape sequences.
    public nonisolated static func shouldAnimate(isTTY: Bool, environment: [String: String]) -> Bool {
        guard isTTY, let term = environment["TERM"], !term.isEmpty, term != "dumb" else { return false }
        return true
    }

    /// Reopens any of descriptors 0–2 that is closed at launch on /dev/null, so no
    /// file the guard opens later (the state file) can become stdout and collect log lines.
    public nonisolated static func reopenClosedStandardDescriptors() {
        for descriptor in [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO] where fcntl(descriptor, F_GETFD) == -1 {
            let opened = open("/dev/null", descriptor == STDIN_FILENO ? O_RDONLY : O_WRONLY)
            if opened >= 0 && opened != descriptor {
                dup2(opened, descriptor)
                close(opened)
            }
        }
    }

    /// Local time as `HH:MM:SS`. Nonisolated: it only calls libc, and it is the default `timestamp`.
    public nonisolated static func clockTimestamp() -> String {
        var now = time(nil)
        var parts = tm()
        localtime_r(&now, &parts)
        var buffer = [CChar](repeating: 0, count: 16)
        let count = strftime(&buffer, buffer.count, "%H:%M:%S", &parts)
        return String(decoding: buffer[..<count].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// The device path of the terminal on `fd`, such as `/dev/ttys003`.
    private static func terminalPath(of fd: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard ttyname_r(fd, &buffer, buffer.count) == 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// Writes queued output until it is all out or the terminal takes no more. Any error other than
    /// "would block" (the terminal or the pipe is gone) drops everything: nothing can be shown now.
    private func flush() {
        while let chunk = queue.first {
            let count = chunk.bytes[sent...].withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
            if count > 0 {
                sent += count
                if sent == chunk.bytes.count {
                    queue.removeFirst()
                    sent = 0
                }
            } else if count == -1 && errno == EINTR {
                continue
            } else if count == -1 && errno == EAGAIN {
                return
            } else {
                queue.removeAll()
                sent = 0
                return
            }
        }
    }

    /// Keeps the queue within `queueLimit` by dropping the oldest log lines. A chunk that is partly
    /// written stays, and so do frames and the final text.
    private func trim() {
        var excess = queuedBytes - Self.queueLimit
        var index = 0
        while excess > 0, index < queue.count {
            if queue[index].droppable && !(index == 0 && sent > 0) {
                excess -= queue[index].bytes.count
                queue.remove(at: index)
            } else {
                index += 1
            }
        }
    }

    /// Gives up on a terminal that is still stalled at exit. The part of a chunk it took may have
    /// left autowrap off, a colour on or the cursor hidden. So once the owl has drawn, the output
    /// the terminal holds (which the user never saw) is discarded, and a reset and the final line
    /// take its place. Anything else is left as it is: the process is about to exit.
    private func abandon() {
        guard drawing, nonBlocking, tcflush(descriptor, TCOFLUSH) == 0 else { return }
        let reset = Self.resetColour + Self.wrapOn + Self.showCursor + "\r\n" + (finalText.map { $0 + "\n" } ?? "")
        queue = [Chunk(bytes: Array(reset.utf8), droppable: false)]
        sent = 0
        flush()
        queue.removeAll()
        sent = 0
    }
}
