// Author: Yaroslav Stanislavyk
import Foundation

/// The mock `pmset` behind the test hook. It logs every call to `calls.log` first,
/// then applies `set-delay`, `ignore-set` and `kernel-lag` from files next to it. The delayed kernel
/// write runs detached from the caller's pipe, so it cannot hold `Spawn` up.
enum MockPMSet {
    static let script = """
        #!/bin/sh
        dir=$(cd "$(dirname "$0")" && pwd)
        # Write, then rename: a reader never sees a half-written flag file, as with the real pmset.
        set_flag() { echo "$2" > "$dir/.$1.$$"; mv -f "$dir/.$1.$$" "$dir/$1"; }
        if [ "$1" = "sleepnow" ]; then echo "sleepnow" >> "$dir/calls.log"; exit 0; fi
        if [ "$1" = "-a" ] && [ "$2" = "disablesleep" ]; then
          value=$3
          echo "disablesleep $value" >> "$dir/calls.log"
          if [ -f "$dir/set-delay" ]; then sleep "$(cat "$dir/set-delay")"; fi
          if [ -f "$dir/ignore-set" ] && [ "$(cat "$dir/ignore-set")" = "$value" ]; then exit 0; fi
          set_flag flag-saved "$value"
          lag=0; if [ -f "$dir/kernel-lag" ]; then lag=$(cat "$dir/kernel-lag"); fi
          if [ "$lag" = "0" ]; then set_flag flag-kernel "$value"
          else ( sleep "$lag"; set_flag flag-kernel "$value" ) </dev/null >/dev/null 2>&1 & fi
          exit 0
        fi
        echo "mock pmset: unexpected arguments: $*" >&2
        exit 64

        """

    static func install(in directory: String) throws {
        try installScript(script, as: "pmset", in: directory)
    }

    /// Writes an executable script, e.g. a `pmset` that fails or hangs.
    static func installScript(_ text: String, as name: String, in directory: String) throws {
        let path = (directory as NSString).appendingPathComponent(name)
        try text.write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    }
}
