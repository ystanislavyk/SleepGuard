// Author: Yaroslav Stanislavyk
import Darwin
import Dispatch
import Synchronization

/// Everything the guard reacts to.
public enum Event: Sendable, Equatable {
    case signal(Int32)
    case tick
}

/// The first stop signal that arrived. The signal queue records it, and
/// startup reads it on the main actor before the event loop has taken anything from the stream.
public final class StopRequest: Sendable {
    private let first = Mutex<Int32?>(nil)

    public init() {}

    public var signal: Int32? { first.withLock { $0 } }

    func record(_ number: Int32) {
        first.withLock { if $0 == nil { $0 = number } }
    }
}

/// Turns signals and a periodic tick into one stream of events.
public enum Events {
    /// The signals that stop the guard. In a bash script an EXIT trap covers most of these for
    /// free; a Swift program dies from them without any cleanup unless each one is listed here.
    /// Ctrl+Z stops the guard cleanly rather than suspending it with the flag at 1. `abort()` still
    /// ends the process, because it resets SIGABRT to its default and raises it again. The fault
    /// signals (SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGTRAP, SIGEMT, SIGSYS) stay out on purpose:
    /// ignoring one would turn a crash into a hang.
    public static let stopSignals: [Int32] = [
        SIGHUP, SIGINT, SIGQUIT, SIGTERM, SIGUSR1, SIGUSR2, SIGALRM, SIGTSTP, SIGXCPU, SIGVTALRM, SIGPROF,
        SIGABRT,
    ]

    /// Called at launch, before the guard starts. A dead pipe, background terminal I/O and a file-size
    /// limit then fail quietly instead of killing or suspending the guard. SIGCHLD goes back to its
    /// default so that no child is reaped behind the waitpid loop's back. macOS reaps automatically
    /// when a process itself ignores SIGCHLD; an inherited ignore loses that at exec (verified), so
    /// the reset is cheap insurance.
    public static func prepareDispositions() {
        signal(SIGCHLD, SIG_DFL)
        for number in [SIGPIPE, SIGTTIN, SIGTTOU, SIGXFSZ] { signal(number, SIG_IGN) }
    }

    /// For each signal: create and resume a dispatch source first, and only then set the signal to
    /// ignored. A signal landing between the two gets its default action, which can only happen
    /// before anything on the system has changed. From then on it is an event: kqueue still reports
    /// an ignored signal, and the OS never kills the process with it. The buffer is unbounded, so a
    /// signal that arrives before anyone reads the stream is kept. The first one is also recorded in
    /// `stopRequest`, before its event is posted.
    public static func start(
        signals: [Int32] = stopSignals, tick: Duration, stopRequest: StopRequest? = nil
    ) -> AsyncStream<Event> {
        AsyncStream { continuation in
            let queue = DispatchQueue(label: "sleepguard.signals")
            var sources: [DispatchSourceSignal] = []
            for number in signals {
                let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
                source.setEventHandler {
                    stopRequest?.record(number)
                    continuation.yield(.signal(number))
                }
                source.resume()
                signal(number, SIG_IGN)
                sources.append(source)
            }
            // Starts off the main actor: it only sleeps and posts, and never touches guard state.
            let ticker = Task { @concurrent in
                while !Task.isCancelled {
                    try? await Task.sleep(for: tick)
                    guard !Task.isCancelled else { break }
                    continuation.yield(.tick)
                }
            }
            let held = sources
            continuation.onTermination = { _ in
                ticker.cancel()
                for source in held { source.cancel() }
            }
        }
    }

    /// The signal's name with a hint of where it came from, for the log.
    public static func signalName(_ number: Int32) -> String {
        switch number {
        case SIGINT: "SIGINT (Ctrl+C)"
        case SIGHUP: "SIGHUP (window closed)"
        case SIGTERM: "SIGTERM (kill)"
        case SIGQUIT: "SIGQUIT (Ctrl+\\)"
        case SIGTSTP: "SIGTSTP (Ctrl+Z)"
        case SIGUSR1: "SIGUSR1"
        case SIGUSR2: "SIGUSR2"
        case SIGALRM: "SIGALRM"
        case SIGXCPU: "SIGXCPU"
        case SIGVTALRM: "SIGVTALRM"
        case SIGPROF: "SIGPROF"
        default: "signal \(number)"
        }
    }
}
