// Author: Yaroslav Stanislavyk
import Testing

extension Tag {
    /// Reads the real machine, read-only: no writes, no root.
    @Tag static var hardware: Self
    /// Runs the built `sleepguard` binary against the test hook.
    @Tag static var process: Self
}
