// Author: Yaroslav Stanislavyk
import Darwin
import Foundation
import Testing

@testable import SleepguardCore

/// One writer for log lines and the owl's status line, so they never
/// garble, and a terminal that stops taking output never blocks the guard. Blocking output goes to
/// a scratch file; the timestamp is fixed at "12:00:00". Main-actor isolated like `Output`;
/// `deinit` touches only Sendable `let`s.
@MainActor final class TerminalTests {
    static let hide = "\u{1B}[?25l"
    static let show = "\u{1B}[?25h"
    static let clear = "\r\u{1B}[K"
    static let wrapOff = "\u{1B}[?7l"
    static let wrapOn = "\u{1B}[?7h"
    /// What `clear` sends on the author's Mac (TERM=xterm-256color): scrollback, home, screen.
    static let clearScreen = "\u{1B}[3J\u{1B}[H\u{1B}[2J"

    let scratch: Scratch
    let path: String
    let descriptor: Int32

    init() throws {
        scratch = try Scratch()
        path = scratch.path("terminal.out")
        descriptor = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
    }

    deinit {
        close(descriptor)
        scratch.remove()
    }

    func written() -> String { (try? String(contentsOfFile: path, encoding: .utf8)) ?? "" }

    func terminal(owl: Bool) -> TerminalOutput {
        TerminalOutput(fd: descriptor, owl: owl, timestamp: { "12:00:00" })
    }

    /// A frame as drawn: autowrap off, clear the line, the text, autowrap back on.
    static func frame(_ text: String) -> String { wrapOff + clear + text + wrapOn }

    @Test func withoutTheOwlALogLineIsPlainTimestampedText() {
        terminal(owl: false).log("x")
        #expect(written() == "12:00:00  x\n")
    }

    @Test func withoutTheOwlStatusAndFinishWriteNothing() {
        let terminal = terminal(owl: false)
        terminal.status("S")
        terminal.finish("F")
        #expect(written() == "")
    }

    /// Nothing is hidden until the owl actually draws, so a refusal can never leave the user's
    /// cursor hidden.
    @Test func theCursorIsHiddenWithTheFirstStatusLineOnly() {
        let terminal = terminal(owl: true)
        #expect(written() == "")
        terminal.status("S")
        terminal.status("T")
        #expect(written() == Self.hide + Self.frame("S") + Self.frame("T"))
    }

    /// DECAWM: a status line wider than the window is cut at the edge instead of wrapping into
    /// fragments, and autowrap is back on as soon as the frame is drawn.
    @Test func framesAreDrawnWithAutowrapOff() {
        terminal(owl: true).status("S")
        #expect(written() == Self.hide + Self.wrapOff + Self.clear + "S" + Self.wrapOn)
    }

    @Test func withTheOwlALogLineClearsTheStatusLineAndRedrawsIt() {
        let terminal = terminal(owl: true)
        terminal.status("S")
        terminal.log("x")
        let redrawn = Self.clear + "12:00:00  x\n" + Self.wrapOff + "S" + Self.wrapOn
        #expect(written() == Self.hide + Self.frame("S") + redrawn)
    }

    @Test func aLogLineBeforeAnyStatusIsAPlainLine() {
        terminal(owl: true).log("x")
        #expect(written() == "12:00:00  x\n")
    }

    @Test func finishPrintsTheFinalLineThenShowsTheCursor() {
        let terminal = terminal(owl: true)
        terminal.status("S")
        terminal.finish("F")
        #expect(written() == Self.hide + Self.frame("S") + Self.clear + "F\n" + Self.show)
    }

    @Test func finishWithoutAFinalLineStillShowsTheCursor() {
        let terminal = terminal(owl: true)
        terminal.status("S")
        terminal.finish(nil)
        #expect(written() == Self.hide + Self.frame("S") + Self.clear + Self.show)
    }

    @Test func finishBeforeAnyStatusPrintsOnlyTheFinalLine() {
        terminal(owl: true).finish("F")
        #expect(written() == "F\n")
    }

    /// Every launch starts on a clean window, its scrollback included.
    @Test func clearWipesTheWindowAndItsScrollback() {
        terminal(owl: true).clear()
        #expect(written() == Self.clearScreen)
    }

    /// Pipes and files never get escape sequences.
    @Test func withoutTheOwlClearWritesNothing() {
        terminal(owl: false).clear()
        #expect(written() == "")
    }

    /// Stopping runs once, but a late tick or a second finish must never draw after the last line.
    @Test func afterFinishNothingMoreIsDrawn() {
        let terminal = terminal(owl: true)
        terminal.status("S")
        terminal.finish("F")
        terminal.status("T")
        terminal.finish("again")
        #expect(written() == Self.hide + Self.frame("S") + Self.clear + "F\n" + Self.show)
    }

    @Test(arguments: [
        (false, "xterm-256color" as String?, false),
        (true, nil, false),
        (true, "", false),
        (true, "dumb", false),
        (true, "xterm-256color", true),
    ])
    func theOwlAnimatesOnlyOnARealTerminal(_ row: (isTTY: Bool, term: String?, animate: Bool)) {
        var environment: [String: String] = [:]
        if let term = row.term { environment["TERM"] = term }
        #expect(TerminalOutput.shouldAnimate(isTTY: row.isTTY, environment: environment) == row.animate)
    }

    @Test func clockTimestampIsHoursMinutesSeconds() {
        #expect(TerminalOutput.clockTimestamp().wholeMatch(of: /\d\d:\d\d:\d\d/) != nil)
    }

    /// With SIGPIPE ignored (as `main` does), a vanished reader must not crash the guard.
    @Test func writingToAPipeWithNoReaderReturnsNormally() {
        signal(SIGPIPE, SIG_IGN)
        var ends: [Int32] = [-1, -1]
        #expect(pipe(&ends) == 0)
        close(ends[0])
        let terminal = TerminalOutput(fd: ends[1], owl: true, timestamp: { "12:00:00" })
        terminal.status("S")
        terminal.log("x")
        terminal.finish("F")
        close(ends[1])
    }

    // MARK: A terminal that stops taking output

    /// A non-blocking pipe that takes nothing more, as a terminal does after Ctrl+S. A non-blocking
    /// writer owns its descriptor, so the test keeps and closes only the read end.
    func stalledPipe() -> (reader: Int32, writer: Int32) {
        var ends: [Int32] = [-1, -1]
        #expect(pipe(&ends) == 0)
        for end in ends { _ = fcntl(end, F_SETFL, fcntl(end, F_GETFL) | O_NONBLOCK) }
        let junk = [UInt8](repeating: UInt8(ascii: "."), count: 4096)
        while write(ends[1], junk, junk.count) > 0 {}
        return (ends[0], ends[1])
    }

    func stalledTerminal(owl: Bool) -> (reader: Int32, output: TerminalOutput) {
        let pipe = stalledPipe()
        return (pipe.reader, TerminalOutput(fd: pipe.writer, owl: owl, nonBlocking: true, timestamp: { "12:00:00" }))
    }

    /// Everything that reaches the reader once it starts reading again, flushing `output` in
    /// between, without the junk that stalled the pipe.
    func collect(_ reader: Int32, from output: TerminalOutput) -> String {
        var bytes: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 65_536)
        var quiet = 0
        while quiet < 3 {
            output.drain(within: .zero)
            let count = read(reader, &buffer, buffer.count)
            if count > 0 {
                bytes += buffer[..<count]
                quiet = 0
            } else {
                quiet += 1
            }
        }
        return String(decoding: bytes.drop { $0 == UInt8(ascii: ".") }, as: UTF8.self)
    }

    /// Unlike a frame or a log line, the clear is never dropped: a terminal stalled at launch gets it
    /// first once it takes output again, even after the queue limit has dropped the oldest lines.
    @Test func aStalledTerminalStillGetsTheClearFirstWhenLinesAreDropped() {
        let (reader, output) = stalledTerminal(owl: true)
        defer { close(reader) }
        output.clear()
        let filler = String(repeating: "x", count: 90)
        for number in 0..<2000 { output.log("\(number) \(filler)") }
        let seen = collect(reader, from: output)
        #expect(seen.hasPrefix(Self.clearScreen + "12:00:00  "))
        #expect(!seen.hasPrefix(Self.clearScreen + "12:00:00  0 "), "the oldest lines were dropped")
        #expect(seen.hasSuffix("12:00:00  1999 \(filler)\n"))
    }

    @Test func logLinesWaitForAStalledTerminalAndKeepTheirOrder() {
        let (reader, output) = stalledTerminal(owl: false)
        defer { close(reader) }
        output.log("a")
        output.log("b")
        #expect(collect(reader, from: output) == "12:00:00  a\n12:00:00  b\n")
    }

    /// A frame the terminal takes none of is dropped whole: the next frame shows the state anyway,
    /// and nothing is left half-drawn. The first frame actually drawn hides the cursor.
    @Test func framesAStalledTerminalDoesNotTakeAreDropped() {
        let (reader, output) = stalledTerminal(owl: true)
        defer { close(reader) }
        output.status("S1")
        output.status("S2")
        #expect(collect(reader, from: output) == "")
        output.status("S3")
        #expect(collect(reader, from: output) == Self.hide + Self.frame("S3"))
    }

    @Test func aStalledTerminalKeepsOnlyTheNewestLinesWithinTheLimit() {
        let (reader, output) = stalledTerminal(owl: false)
        defer { close(reader) }
        let filler = String(repeating: "x", count: 90)
        for number in 0..<2000 { output.log("\(number) \(filler)") }
        #expect(output.queuedBytes <= TerminalOutput.queueLimit)
        let lines = collect(reader, from: output).split(separator: "\n")
        #expect((500...700).contains(lines.count))
        #expect(lines.first == "12:00:00  \(2000 - lines.count) \(filler)", "the newest lines, in order")
        #expect(lines.last == "12:00:00  1999 \(filler)")
    }

    /// At exit the queued text gets a bounded time to drain, and then the guard exits anyway.
    @Test func drainGivesUpAfterItsLimit() {
        let (reader, output) = stalledTerminal(owl: false)
        defer { close(reader) }
        output.log("x")
        let start = ContinuousClock.now
        output.drain(within: .milliseconds(300))
        let elapsed = start.duration(to: .now)
        #expect(elapsed >= .milliseconds(300))
        #expect(elapsed < .seconds(2))
    }

    /// A writer for the pseudo-terminal, proven to hold a private non-blocking descriptor before
    /// anything stalls the terminal: on a blocking one, writing to a stalled terminal never returns,
    /// and the whole run would hang instead of failing here.
    func terminalWriter(_ terminal: PseudoTerminal, shared: Int32, owl: Bool) throws -> TerminalOutput {
        let output = TerminalOutput.forDescriptor(shared, owl: owl, timestamp: { "12:00:00" })
        try #require(output.nonBlocking)
        try #require(output.descriptor != shared)
        try #require(fcntl(output.descriptor, F_GETFL) & O_NONBLOCK != 0)
        return output
    }

    /// On a terminal, output goes through a private non-blocking descriptor opened by
    /// name. The descriptor shared with the shell never turns non-blocking.
    @Test func aTerminalGetsItsOwnNonBlockingDescriptor() throws {
        let terminal = try PseudoTerminal()
        let shared = open(terminal.slavePath, O_WRONLY | O_NOCTTY)
        try #require(shared >= 0)
        defer { close(shared) }
        let output = try terminalWriter(terminal, shared: shared, owl: false)
        #expect(fcntl(shared, F_GETFL) & O_NONBLOCK == 0)
        try terminal.stall()
        output.log("x")
        _ = terminal.readAvailable()
        output.drain(within: .seconds(1))
        #expect(String(decoding: terminal.readAvailable(), as: UTF8.self) == "12:00:00  x\n")
    }

    /// Every controlled exit gives the cursor back. A terminal still stalled when the
    /// drain gives up may hold part of a frame (autowrap off, a colour, the cursor hidden), so its
    /// queue is discarded and a reset plus the final line take its place.
    @Test func aTerminalStillStalledAtExitGetsASaneStateBack() throws {
        let terminal = try PseudoTerminal()
        let shared = open(terminal.slavePath, O_WRONLY | O_NOCTTY)
        try #require(shared >= 0)
        defer { close(shared) }
        let output = try terminalWriter(terminal, shared: shared, owl: true)
        output.status("S")
        try terminal.stall()
        output.log("x")
        output.finish("F")
        output.drain(within: .milliseconds(200))
        let seen = String(decoding: terminal.readAvailable(), as: UTF8.self)
        #expect(seen == "\u{1B}[0m" + Self.wrapOn + Self.show + "\r\nF\n")
    }

    /// Pipes and files keep ordinary blocking writes on the descriptor they were given.
    @Test func aPipeKeepsBlockingWritesOnItsOwnDescriptor() {
        var ends: [Int32] = [-1, -1]
        #expect(pipe(&ends) == 0)
        defer { for end in ends { close(end) } }
        let output = TerminalOutput.forDescriptor(ends[1], owl: false, timestamp: { "12:00:00" })
        output.log("x")
        var buffer = [UInt8](repeating: 0, count: 64)
        let count = read(ends[0], &buffer, buffer.count)
        #expect(String(decoding: buffer[..<max(0, count)], as: UTF8.self) == "12:00:00  x\n")
        #expect(fcntl(ends[1], F_GETFL) & O_NONBLOCK == 0)
    }
}
