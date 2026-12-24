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
        let folder = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/sessions")
        let files = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                  let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  info["sessionId"] as? String == sessionID,
                  let pid = (info["pid"] as? NSNumber)?.int32Value,
                  pid > 0, kill(pid, 0) == 0 else { continue }
            // The pid may have been reused by something else since.
            guard let command = command(of: pid)?.lowercased(),
                  command.contains("claude") else { continue }
            return Occupant(pid: pid, tty: tty(of: pid))
        }
        return nil
    }

    /// Stops the claude process: SIGTERM first so it can clean up after itself,
    /// SIGKILL if it has not gone after `timeout`. `done(true)` once the pid is
    /// no longer there; on main.
    static func stop(_ occupant: Occupant, timeout: TimeInterval = 6,
                     done: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let alive: () -> Bool = { kill(occupant.pid, 0) == 0 }
            guard alive() else {
                return DispatchQueue.main.async { done(true) }
            }
            kill(occupant.pid, SIGTERM)
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if !alive() { return DispatchQueue.main.async { done(true) } }
                usleep(200_000)
            }
            kill(occupant.pid, SIGKILL)
            let hardDeadline = Date().addingTimeInterval(2)
            while Date() < hardDeadline {
                if !alive() { return DispatchQueue.main.async { done(true) } }
                usleep(200_000)
            }
            DispatchQueue.main.async { done(false) }
        }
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
