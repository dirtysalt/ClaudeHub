import AppKit

/// "Open in iTerm2": start a shell in a new tab, in the session's directory.
///
/// This drives iTerm2 with AppleScript, so macOS asks once for permission to
/// control iTerm2. Refusing it turns into an error message, not silence.
enum ITerm2 {
    static var appURL: URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.googlecode.iterm2")
    }

    static var isInstalled: Bool { appURL != nil }

    /// Runs off the main thread; `done` gets an error message, or nil, on main.
    static func open(_ session: ClaudeSession, done: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let command = "cd \(ClaudeSession.shellQuote(session.cwd))"
            let error = run(script(opening: command))
            DispatchQueue.main.async { done(error) }
        }
    }

    // MARK: - AppleScript

    private static func quote(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\\", with: "\\\\")
                   .replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    private static func script(opening command: String) -> String {
        return """
        tell application id "com.googlecode.iterm2"
            activate
            if (count of windows) is 0 then
                create window with default profile
            else
                tell current window to create tab with default profile
            end if
            tell current session of current window to write text \(quote(command))
        end tell
        """
    }

    private static func run(_ source: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", source]
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
        do { try process.run() } catch { return error.localizedDescription }
        process.waitUntilExit()
        guard process.terminationStatus != 0 else { return nil }
        let message = String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        if message.contains("-1743") {
            return "ClaudeHub is not allowed to control iTerm2. Turn it on in System Settings → Privacy & Security → Automation."
        }
        return message.isEmpty ? "iTerm2 did not respond." : message
    }
}
