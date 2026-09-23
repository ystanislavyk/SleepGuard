// Author: Yaroslav Stanislavyk
import Darwin
import Testing

@testable import SleepguardCore

/// Detection of tmux and screen by walking parent processes, because `$TMUX` does not
/// survive `sudo`'s env_reset.
@Suite struct AncestryTests {
    static func lookup(_ entries: [pid_t: ProcessEntry]) -> (pid_t) -> ProcessEntry? {
        { entries[$0] }
    }

    @Test func realEntryForThisProcessNamesItsParent() throws {
        let entry = try #require(Ancestry.entry(for: getpid()))
        #expect(entry.parent == getppid())
        #expect(!entry.name.isEmpty)
    }

    @Test func realEntryForAMissingProcessIsNil() {
        #expect(Ancestry.entry(for: 999_999) == nil)
    }

    @Test func tmuxAboveSudoAndTheShellIsFound() {
        let lookup = Self.lookup([
            4: ProcessEntry(parent: 3, name: "sudo"),
            3: ProcessEntry(parent: 2, name: "zsh"),
            2: ProcessEntry(parent: 1, name: "tmux"),
        ])
        #expect(Ancestry.multiplexer(from: 4, lookup: lookup) == "tmux")
    }

    @Test func screenIsFound() {
        let lookup = Self.lookup([
            3: ProcessEntry(parent: 2, name: "bash"),
            2: ProcessEntry(parent: 1, name: "screen"),
        ])
        #expect(Ancestry.multiplexer(from: 3, lookup: lookup) == "screen")
    }

    @Test func processTitleWithASuffixStillMatches() {
        let lookup = Self.lookup([2: ProcessEntry(parent: 1, name: "tmux: server")])
        #expect(Ancestry.multiplexer(from: 2, lookup: lookup) == "tmux")
    }

    @Test func nameThatMerelyContainsTmuxDoesNotMatch() {
        let lookup = Self.lookup([2: ProcessEntry(parent: 1, name: "mytmux")])
        #expect(Ancestry.multiplexer(from: 2, lookup: lookup) == nil)
    }

    @Test func plainTerminalAncestryHasNoMultiplexer() {
        let lookup = Self.lookup([
            4: ProcessEntry(parent: 3, name: "sudo"),
            3: ProcessEntry(parent: 2, name: "zsh"),
            2: ProcessEntry(parent: 1, name: "login"),
        ])
        #expect(Ancestry.multiplexer(from: 4, lookup: lookup) == nil)
    }

    @Test func cyclicChainTerminates() {
        let lookup = Self.lookup([
            5: ProcessEntry(parent: 6, name: "a"),
            6: ProcessEntry(parent: 5, name: "b"),
        ])
        #expect(Ancestry.multiplexer(from: 5, lookup: lookup) == nil)
    }

    @Test func unknownProcessMidChainStopsTheWalk() {
        let lookup = Self.lookup([
            4: ProcessEntry(parent: 3, name: "sudo"),
            2: ProcessEntry(parent: 1, name: "tmux"),
        ])
        #expect(Ancestry.multiplexer(from: 4, lookup: lookup) == nil)
    }

    @Test func walkStopsBeforeLaunchd() {
        let lookup = Self.lookup([
            2: ProcessEntry(parent: 1, name: "zsh"),
            1: ProcessEntry(parent: 0, name: "tmux"),
        ])
        #expect(Ancestry.multiplexer(from: 2, lookup: lookup) == nil)
    }

    @Test func startingProcessIsExaminedToo() {
        let lookup = Self.lookup([2: ProcessEntry(parent: 1, name: "tmux")])
        #expect(Ancestry.multiplexer(from: 2, lookup: lookup) == "tmux")
    }
}
