// Author: Yaroslav Stanislavyk
import Testing

@testable import SleepguardCore

/// Records everything the `Guard` sends to its output, in order. It also holds every `Guard` test
/// to the log format: a log line is one line of printable ASCII. (The owl's status line may use `·`
/// and emoji, so statuses are not checked.)
@MainActor final class CapturingOutput: Output {
    let owlEnabled: Bool
    private(set) var logs: [String] = []
    private(set) var statuses: [String] = []
    private(set) var finished: [String?] = []

    init(owl: Bool = false) {
        owlEnabled = owl
    }

    func log(_ message: String) {
        if !message.unicodeScalars.allSatisfy({ (0x20...0x7E).contains($0.value) }) {
            Issue.record("log line is not one line of printable ASCII: \(message)")
        }
        logs.append(message)
    }

    func status(_ line: String) { statuses.append(line) }
    func finish(_ finalLine: String?) { finished.append(finalLine) }
}
