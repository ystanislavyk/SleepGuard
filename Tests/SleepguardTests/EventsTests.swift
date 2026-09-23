// Author: Yaroslav Stanislavyk
import Darwin
import Testing

@testable import SleepguardCore

/// Signals and ticks arrive as events on one stream, and a signal never kills the
/// process. Only SIGUSR2 and SIGWINCH are delivered here: the test process itself must never start
/// ignoring INT or TERM, and `SpawnTests` resets SIGUSR1 while other suites run.
@Suite(.serialized) struct EventsTests {
    /// The first `count` events, or whatever arrived before `limit` ran out.
    static func first(_ count: Int, of stream: AsyncStream<Event>, within limit: Duration) async -> [Event] {
        await withTaskGroup(of: [Event]?.self) { group in
            group.addTask {
                var events: [Event] = []
                for await event in stream {
                    events.append(event)
                    if events.count == count { break }
                }
                return events
            }
            group.addTask {
                try? await Task.sleep(for: limit)
                return nil
            }
            let result = await group.next() ?? nil
            group.cancelAll()
            return result ?? []
        }
    }

    /// The disposition's handler as an address: 0 is SIG_DFL, 1 is SIG_IGN.
    static func handlerAddress(_ number: Int32) -> Int {
        var action = sigaction()
        sigaction(number, nil, &action)
        return unsafeBitCast(action.__sigaction_u.__sa_handler, to: Int.self)
    }

    /// Starts the stream, and proves SIGUSR2 is ignored before a test sends it to this process: its
    /// default action would end the whole test run. It is reset first, so the check can fail.
    static func startIgnoringSIGUSR2(
        _ signals: [Int32], stopRequest: StopRequest? = nil
    ) throws -> AsyncStream<Event> {
        signal(SIGUSR2, SIG_DFL)
        let stream = Events.start(signals: signals, tick: .seconds(60), stopRequest: stopRequest)
        try #require(handlerAddress(SIGUSR2) == 1, "Events.start must ignore SIGUSR2 before it is sent")
        return stream
    }

    @Test func ticksArriveAtTheConfiguredPace() async {
        let start = ContinuousClock.now
        let events = await Self.first(3, of: Events.start(signals: [], tick: .milliseconds(50)), within: .seconds(5))
        let elapsed = start.duration(to: .now)
        #expect(events == [.tick, .tick, .tick])
        #expect(elapsed >= .milliseconds(100), "ticks must be paced, not a busy loop")
        #expect(elapsed < .seconds(2))
    }

    @Test func aSignalBecomesAnEventInsteadOfKillingTheProcess() async throws {
        let stream = try Self.startIgnoringSIGUSR2([SIGUSR2])
        kill(getpid(), SIGUSR2)
        let events = await Self.first(1, of: stream, within: .seconds(2))
        #expect(events == [.signal(SIGUSR2)])
    }

    /// A Ctrl+C during startup, before the event loop begins, must still stop the guard.
    @Test func aSignalBeforeTheConsumerStartsIsKept() async throws {
        let stream = try Self.startIgnoringSIGUSR2([SIGUSR2])
        kill(getpid(), SIGUSR2)
        try await Task.sleep(for: .milliseconds(100))
        let events = await Self.first(1, of: stream, within: .seconds(2))
        #expect(events == [.signal(SIGUSR2)])
    }

    /// A stop signal is also recorded where startup can see it before the event
    /// loop runs. Only the first one counts.
    @Test func theFirstSignalIsRecordedAsTheStopRequest() async throws {
        let request = StopRequest()
        let stream = try Self.startIgnoringSIGUSR2([SIGUSR2, SIGWINCH], stopRequest: request)
        #expect(request.signal == nil)
        kill(getpid(), SIGUSR2)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while request.signal == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        kill(getpid(), SIGWINCH)
        let events = await Self.first(2, of: stream, within: .seconds(2))
        #expect(events == [.signal(SIGUSR2), .signal(SIGWINCH)])
        #expect(request.signal == SIGUSR2)
    }

    /// Exactly the documented stop signals. The CPU fault signals stay out on purpose:
    /// ignoring one would turn a crash into a hang.
    @Test func stopSignalsAreTheDocumentedOnes() {
        let expected: Set<Int32> = [
            SIGHUP, SIGINT, SIGQUIT, SIGABRT, SIGTERM, SIGUSR1, SIGUSR2, SIGALRM, SIGTSTP, SIGXCPU, SIGVTALRM,
            SIGPROF,
        ]
        #expect(Set(Events.stopSignals) == expected)
        #expect(Events.stopSignals.count == expected.count)
        #expect(Set(Events.stopSignals).isDisjoint(with: [SIGTRAP, SIGEMT, SIGSYS, SIGKILL, SIGSTOP]))
    }

    /// A dead pipe, background terminal I/O and a file-size limit fail quietly, and
    /// SIGCHLD is at its default, so that child statuses can be collected. Each signal first gets a
    /// no-op handler, so every expectation starts from a state that preparing must change. (A caught
    /// signal neither ends this process nor reaps its children.)
    @Test func preparationIgnoresTheQuietSignalsAndDefaultsSIGCHLD() {
        for number in [SIGCHLD, SIGPIPE, SIGTTIN, SIGTTOU, SIGXFSZ] { signal(number) { _ in } }
        Events.prepareDispositions()
        for number in [SIGPIPE, SIGTTIN, SIGTTOU, SIGXFSZ] {
            #expect(Self.handlerAddress(number) == 1, "signal \(number) must be ignored")
        }
        #expect(Self.handlerAddress(SIGCHLD) == 0)
    }

    @Test(arguments: [
        (SIGINT, "SIGINT (Ctrl+C)"), (SIGHUP, "SIGHUP (window closed)"), (SIGTERM, "SIGTERM (kill)"),
        (SIGQUIT, "SIGQUIT (Ctrl+\\)"), (SIGTSTP, "SIGTSTP (Ctrl+Z)"), (SIGUSR1, "SIGUSR1"), (SIGUSR2, "SIGUSR2"),
        (SIGALRM, "SIGALRM"), (SIGXCPU, "SIGXCPU"), (SIGVTALRM, "SIGVTALRM"), (SIGPROF, "SIGPROF"),
        (64, "signal 64"),
    ])
    func signalNamesCarryAHumanHint(_ row: (number: Int32, name: String)) {
        #expect(Events.signalName(row.number) == row.name)
    }
}
