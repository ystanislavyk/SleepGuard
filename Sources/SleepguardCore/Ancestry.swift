// Author: Yaroslav Stanislavyk
import Darwin

/// One process as the kernel reports it.
public struct ProcessEntry: Sendable, Equatable {
    public let parent: pid_t
    /// The short command name (`p_comm`, at most 16 bytes).
    public let name: String

    public init(parent: pid_t, name: String) {
        self.parent = parent
        self.name = name
    }
}

/// Facts about where sleepguard runs.
public enum Ancestry {
    public static let multiplexers = ["tmux", "screen"]

    /// The parent and short name of `pid`, straight from the kernel, or nil if there is no such process.
    public static func entry(for pid: pid_t) -> ProcessEntry? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let name = withUnsafeBytes(of: info.kp_proc.p_comm) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        return ProcessEntry(parent: info.kp_eproc.e_ppid, name: name)
    }

    /// The first multiplexer found walking up from `pid`, the starting process included. The walk
    /// stops before launchd (pid 1), at a process that cannot be looked up, or after `maxDepth` hops.
    public static func multiplexer(
        from pid: pid_t,
        maxDepth: Int = 32,
        lookup: (pid_t) -> ProcessEntry? = entry(for:)
    ) -> String? {
        var current = pid
        for _ in 0..<maxDepth {
            guard current > 1, let entry = lookup(current) else { return nil }
            if let match = multiplexers.first(where: { entry.name.hasPrefix($0) }) { return match }
            current = entry.parent
        }
        return nil
    }

    public static var isRoot: Bool { geteuid() == 0 }
}
