import Foundation

/// Where a Claude session runs inside a tmux server: one window of the shared
/// `claudehub` session (or whichever session lark-bridge used).
struct TmuxTarget: Hashable {
    let session: String
    let windowID: String        // "@2"
}

/// Finds the tmux window a conversation is running in, so ClaudeHub can end
/// it before resuming the conversation as a tab of its own.
///
/// lark-bridge starts sessions with `tmux new-window` and records the
/// conversation on the window as `@claude_session_id`. Windows made before
/// that only have a pid to go by: the claude process's ancestors lead up to
/// the pane's shell.
enum TmuxSessions {
    static let sessionOption = "@claude_session_id"

    static let executable: String? = {
        let fm = FileManager.default
        return ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"]
            .first { fm.isExecutableFile(atPath: $0) }
    }()

    static func target(forSessionID id: String) -> TmuxTarget? {
        if let out = run(["list-windows", "-a", "-F",
                          "#{session_name}\t#{window_id}\t#{\(sessionOption)}"]) {
            for line in out.split(separator: "\n") {
                let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
                guard parts.count >= 3, parts[2] == id else { continue }
                return TmuxTarget(session: String(parts[0]), windowID: String(parts[1]))
            }
        }
        guard let occupant = LiveClaudeSession.occupant(of: id) else { return nil }
        return target(forPID: occupant.pid)
    }

    static func target(forPID pid: Int32) -> TmuxTarget? {
        guard let out = run(["list-panes", "-a", "-F",
                             "#{session_name}\t#{window_id}\t#{pane_pid}"]) else { return nil }
        let parents = processParents()
        for line in out.split(separator: "\n") {
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard parts.count >= 3, let panePID = Int32(parts[2]) else { continue }
            if isDescendant(pid, of: panePID, parents: parents) {
                return TmuxTarget(session: String(parts[0]), windowID: String(parts[1]))
            }
        }
        return nil
    }

    /// Ends the window, and the process in it. Waits (bounded) until tmux has
    /// dropped it, so the caller can resume the conversation right away.
    static func kill(_ target: TmuxTarget) {
        _ = run(["kill-window", "-t", target.windowID])
        for _ in 0..<20 {
            guard let out = run(["list-windows", "-a", "-F", "#{window_id}"]),
                  out.split(separator: "\n").contains(where: {
                      $0.trimmingCharacters(in: .whitespaces) == target.windowID
                  }) else { return }
            usleep(100_000)
        }
    }

    private static func isDescendant(_ pid: Int32, of ancestor: Int32, parents: [Int32: Int32]) -> Bool {
        var current = pid
        for _ in 0..<16 {
            // The pane's shell often exec'd claude in place, so they share a pid.
            if current == ancestor { return true }
            guard let parent = parents[current], parent > 1 else { return false }
            current = parent
        }
        return false
    }

    private static func processParents() -> [Int32: Int32] {
        guard let out = LiveClaudeSession.ps(["-axo", "pid=,ppid="]) else { return [:] }
        var parents: [Int32: Int32] = [:]
        for line in out.split(separator: "\n") {
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard parts.count >= 2, let pid = Int32(parts[0]), let ppid = Int32(parts[1]) else { continue }
            parents[pid] = ppid
        }
        return parents
    }

    static func run(_ arguments: [String]) -> String? {
        guard let executable else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .newlines)
    }
}
