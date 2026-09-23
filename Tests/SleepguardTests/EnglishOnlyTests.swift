// Author: Yaroslav Stanislavyk
import Foundation
import Testing

/// Everything the program prints is English. The sources are scanned, so a message that no
/// test happens to trigger is covered too.
@Suite struct EnglishOnlyTests {
    @Test func sourcesContainNoCyrillicText() throws {
        let sources = Scratch.packageRoot().appendingPathComponent("Sources")
        let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var scanned = 0
        for case let file as URL in files where file.pathExtension == "swift" {
            scanned += 1
            let text = try String(contentsOf: file, encoding: .utf8)
            for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
            where line.unicodeScalars.contains(where: { (0x0400...0x052F).contains($0.value) }) {
                Issue.record("\(file.lastPathComponent):\(index + 1): \(line)")
            }
        }
        #expect(scanned >= 10, "the scan must find the sources")
    }
}
