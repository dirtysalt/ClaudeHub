import Foundation

/// A `claude` process running a conversation outside ClaudeHub — for example
/// one lark-bridge started in tmux.
enum LiveClaudeSession {
    struct Occupant {
        let pid: Int32
        let tty: String?
    }

    /// Claude Code writes `~/.claude/sessions/<pid>.json` for each running CLI,
    /// naming the conversation it is in. A file whose pid is gone is left
    /// over; the pid has to be alive and still be a claude process.
    static func occupant(of sessionID: String) -> Occupant? {
        occupants(of: sessionID).first
    }

    /// Every live claude process on `sessionID`. There can be more than one:
    /// a resume that started while another terminal still had the session open
    /// leaves two.
    static func occupants(of sessionID: String) -> [Occupant] {
        let folder = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/sessions")
        let files = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: nil)) ?? []
        var seen = Set<Int32>()
        var result: [Occupant] = []
        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                  let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  info["sessionId"] as? String == sessionID,
                  let pid = (info["pid"] as? NSNumber)?.int32Value,
                  pid > 0, !seen.contains(pid), kill(pid, 0) == 0 else { continue }
            // The pid may have been reused by something else since.
            guard let command = command(of: pid)?.lowercased(),
                  command.contains("claude") else { continue }
            seen.insert(pid)
            result.append(Occupant(pid: pid, tty: tty(of: pid)))
        }
        return result
    }

    /// Stops the claude processes: SIGTERM first so they can clean up after
    /// themselves, SIGKILL if any have not gone after `timeout`. `done(true)`
    /// once none of the pids is left; on main.
    static func stop(_ occupants: [Occupant], timeout: TimeInterval = 6,
                     done: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            func alive() -> [Int32] { occupants.map(\.pid).filter { kill($0, 0) == 0 } }
            guard !alive().isEmpty else {
                return DispatchQueue.main.async { done(true) }
            }
            for pid in alive() { kill(pid, SIGTERM) }
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if alive().isEmpty { return DispatchQueue.main.async { done(true) } }
                usleep(200_000)
            }
            for pid in alive() { kill(pid, SIGKILL) }
            let hardDeadline = Date().addingTimeInterval(2)
            while Date() < hardDeadline {
                if alive().isEmpty { return DispatchQueue.main.async { done(true) } }
                usleep(200_000)
            }
            DispatchQueue.main.async { done(false) }
        }
    }

    /// Whether `pid` is one of `shells` or runs under one of them.
    static func isDescendant(_ pid: Int32, of shells: Set<Int32>) -> Bool {
        guard !shells.isEmpty else { return false }
        guard let out = ps(["-axo", "pid=,ppid="]) else { return false }
        var parents: [Int32: Int32] = [:]
        for line in out.split(separator: "\n") {
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count >= 2, let p = Int32(parts[0]), let pp = Int32(parts[1]) else { continue }
            parents[p] = pp
        }
        var current = pid
        for _ in 0..<16 {
            if shells.contains(current) { return true }
            guard let parent = parents[current], parent > 1 else { return false }
            current = parent
        }
        return false
    }

    private static func command(of pid: Int32) -> String? {
        ps(["-o", "command=", "-p", String(pid)])
    }

    private static func tty(of pid: Int32) -> String? {
        guard let name = ps(["-o", "tty=", "-p", String(pid)]) else { return nil }
        return name.isEmpty || name == "??" ? nil : "/dev/" + name
    }

    static func ps(_ arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        process.waitUntilExit()
        guard let text = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) else { return nil }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
