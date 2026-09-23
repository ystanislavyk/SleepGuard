// Author: Yaroslav Stanislavyk
import Foundation

/// A per-test scratch directory under `sleepguard/tmp/tests/` (never `/tmp`), removed by its owner.
struct Scratch {
    let url: URL

    init() throws {
        url = Self.packageRoot().appendingPathComponent("tmp/tests/\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func path(_ name: String) -> String { url.appendingPathComponent(name).path }

    func remove() { try? FileManager.default.removeItem(at: url) }

    /// The directory holding `Package.swift`, found by walking up from this source file.
    static func packageRoot(from file: String = #filePath) -> URL {
        var directory = URL(fileURLWithPath: file).deletingLastPathComponent()
        while directory.path != "/" {
            if FileManager.default.fileExists(atPath: directory.appendingPathComponent("Package.swift").path) {
                return directory
            }
            directory = directory.deletingLastPathComponent()
        }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    }
}
