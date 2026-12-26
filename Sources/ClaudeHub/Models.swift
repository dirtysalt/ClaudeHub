import Foundation

/// Which command-line agent a conversation belongs to.
enum ChatAgent: Hashable {
    case claude
    case opencode

    var name: String {
        switch self {
        case .claude: return "Claude"
        case .opencode: return "OpenCode"
        }
    }

    /// Two letters for the row's tag.
    var badge: String {
        switch self {
        case .claude: return "CL"
        case .opencode: return "OC"
        }
    }
}

struct ClaudeSession: Identifiable, Hashable {
    let id: String          // session UUID (jsonl filename)
    var title: String
    let cwd: String
    /// When Claude last answered here — read from the transcript, not from
    /// the file's mtime, which every open, resume or background pass bumps.
    let lastActivity: Date
    /// Claude's transcript.
    let fileURL: URL
    /// When the transcript was created — the session's start, which unlike
    /// `lastActivity` never moves, so the sidebar can keep a fixed order.
    var startedAt: Date? = nil
    /// The model the assistant answered with last, e.g. `deepseek-flash` —
    /// lets the sidebar tell a DeepSeek-backed Claude session from Claude.
    var model: String? = nil
    /// Badge and label for the model, from the claude-session-models script.
    var modelBadge: String? = nil
    var modelLabel: String? = nil

    /// The conversation as text, for searching it.
    var transcriptURL: URL? { fileURL }

    var resumeCommand: String {
        "cd \(ClaudeSession.shellQuote(cwd)) && claude --resume \(id)"
    }

    /// Everything Claude Code keeps for this session: the transcript, the
    /// sidecar folder next to it (tool results), and the session's env dir.
    /// Deleting a chat should not leave these behind.
    var artifactURLs: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            fileURL,
            fileURL.deletingPathExtension(),                                  // <uuid>/ sidecar
            home.appendingPathComponent(".claude/session-env/\(id)"),
        ]
    }

    /// Where Claude Code keeps the name you gave the chat, next to the
    /// transcript, so the name outlives the transcript's tail moving on.
    var customTitleURL: URL {
        fileURL.deletingPathExtension().appendingPathComponent("custom-title.json")
    }

    static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

struct ClaudeProject: Identifiable, Hashable {
    let id: String          // cwd
    let name: String
    let path: String
    var sessions: [ClaudeSession]

    var lastActivity: Date { sessions.map(\.lastActivity).max() ?? .distantPast }
}
