import Foundation
import Combine

/// One message of a conversation, in a shape every agent's transcript can be
/// read into and written out from. Switching agents is a translation of these,
/// not a rewrite of either format.
struct AgentLinkError: Error { let message: String }

struct TranscriptTurn {
    enum Role { case user, assistant }
    var role: Role
    var text: String
    /// Tool calls and their results, flattened to lines — the narrative, not
    /// something either CLI could replay.
    var tools: [String]
    var at: Date

    /// What a target transcript gets: the text, then the tool lines.
    var body: String {
        ([text] + tools).filter { !$0.isEmpty }.joined(separator: "\n\n")
    }
}

// MARK: - Claude's transcripts

enum ClaudeTranscript {
    /// `~/.claude/projects/<cwd, every non-alphanumeric → ->/<id>.jsonl`
    ///
    /// Claude Code replaces the whole run of separators, so
    /// `…/CelerData/.claude/worktrees/x` is `…-CelerData--claude-worktrees-x`:
    /// mapping only `/` lands in a folder that does not exist, and a session
    /// started in a worktree then looks empty.
    static func url(sessionID: String, cwd: String) -> URL {
        folder.appendingPathComponent(folderName(for: cwd))
            .appendingPathComponent(sessionID + ".jsonl")
    }

    /// `-Users-dirlt-repo-CelerData--claude-worktrees-x`, as Claude Code names
    /// the folder: every character outside ASCII alphanumerics is a dash.
    static func folderName(for cwd: String) -> String {
        String(cwd.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" })
    }

    private static var folder: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects")
    }

    /// The transcript as it is on disk. The computed path is tried first, then
    /// every project folder by file name — a session written by a Claude
    /// version that encodes paths differently still gets found.
    static func existingURL(sessionID: String, cwd: String) -> URL? {
        let computed = url(sessionID: sessionID, cwd: cwd)
        if FileManager.default.fileExists(atPath: computed.path) { return computed }
        let dirs = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: nil)) ?? []
        return dirs.lazy
            .map { $0.appendingPathComponent(sessionID + ".jsonl") }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    static func read(_ url: URL) -> [TranscriptTurn] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        var turns: [TranscriptTurn] = []
        for line in text.split(separator: "\n") {
            guard let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["isSidechain"] as? Bool != true,
                  let type = object["type"] as? String, type == "user" || type == "assistant",
                  let message = object["message"] as? [String: Any] else { continue }
            let stamp = (object["timestamp"] as? String).flatMap(Self.date) ?? Date()
            var text = ""
            var tools: [String] = []
            switch message["content"] {
            case let value as String:
                text = value
            case let blocks as [[String: Any]]:
                for block in blocks {
                    switch block["type"] as? String {
                    case "text":
                        text += (block["text"] as? String ?? "") + "\n"
                    case "tool_use":
                        let name = block["name"] as? String ?? "tool"
                        tools.append("→ \(name): \(Self.summary(block["input"]))")
                    case "tool_result":
                        tools.append("← \(Self.summary(block["content"]))")
                    default:
                        break
                    }
                }
            default:
                continue
            }
            text = Self.strip(text).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty || !tools.isEmpty else { continue }
            // A tool result arrives as a user message; it belongs to the
            // assistant turn before it rather than to a new one.
            if type == "user", text.isEmpty, let last = turns.last, last.role == .assistant {
                turns[turns.count - 1].tools += tools
                continue
            }
            turns.append(TranscriptTurn(role: type == "user" ? .user : .assistant,
                                        text: text, tools: tools, at: stamp))
        }
        return turns
    }

    /// Appends to an existing transcript (or starts one), chaining `parentUuid`
    /// off whatever is already there.
    ///
    /// Appending is not enough to make the turns visible: Claude Code resumes
    /// from the leaf recorded in the file's last `last-prompt` line, not from
    /// the last message in the file, so that pointer is moved too.
    @discardableResult
    static func append(_ turns: [TranscriptTurn], to url: URL, sessionID: String, cwd: String) -> String? {
        guard !turns.isEmpty else { return nil }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        var parent = lastUUID(of: url)
        var lines: [String] = []
        for turn in turns {
            let uuid = UUID().uuidString.lowercased()
            var object: [String: Any] = [
                "type": turn.role == .user ? "user" : "assistant",
                "uuid": uuid,
                "parentUuid": parent ?? NSNull(),
                "sessionId": sessionID,
                "cwd": cwd,
                "timestamp": Self.stamp(turn.at),
                "version": "2.1.336",
                "userType": "external",
                "isSidechain": false,
                "message": [
                    "role": turn.role == .user ? "user" : "assistant",
                    "content": [["type": "text", "text": turn.body]],
                ],
            ]
            if turn.role == .assistant { object["message"] = [
                "role": "assistant", "model": "claude",
                "content": [["type": "text", "text": turn.body]],
            ] }
            parent = uuid
            guard let data = try? JSONSerialization.data(withJSONObject: object),
                  let line = String(data: data, encoding: .utf8) else { continue }
            lines.append(line)
        }
        guard !lines.isEmpty else { return nil }
        let text = lines.joined(separator: "\n") + "\n"
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(text.utf8))
            try? handle.close()
        } else {
            try? text.write(to: url, atomically: true, encoding: .utf8)
        }
        if let last = parent { moveLeaf(to: last, in: url, sessionID: sessionID) }
        return parent
    }

    /// Points the session's leaf at what was just appended, so the next
    /// `--resume` continues from there instead of the branch it left behind.
    private static func moveLeaf(to uuid: String, in url: URL, sessionID: String) {
        let prompt = lastPromptText(of: url) ?? ""
        let entry: [String: Any] = ["type": "last-prompt", "lastPrompt": prompt,
                                    "leafUuid": uuid, "sessionId": sessionID]
        guard let data = try? JSONSerialization.data(withJSONObject: entry),
              let line = String(data: data, encoding: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data((line + "\n").utf8))
            try? handle.close()
        }
    }

    private static func lastPromptText(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let start = size > 262_144 ? size - 262_144 : 0
        try? handle.seek(toOffset: start)
        guard let data = try? handle.readToEnd(), let text = String(data: data, encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n").reversed()
        where line.contains("\"last-prompt\"") {
            guard let lineData = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else { continue }
            return object["lastPrompt"] as? String ?? ""
        }
        return nil
    }

    /// The uuid of the last entry, so an appended turn hangs off it. Read from
    /// the tail: transcripts run to megabytes.
    private static func lastUUID(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let start = size > 131_072 ? size - 131_072 : 0
        try? handle.seek(toOffset: start)
        guard let data = try? handle.readToEnd(), let text = String(data: data, encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n").reversed() {
            guard let lineData = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else { continue }
            if let uuid = object["uuid"] as? String { return uuid }
        }
        return nil
    }

    /// Claude Code's own bookkeeping — system reminders, slash-command echoes,
    /// pasted-image stand-ins — is noise in another agent's history.
    private static func strip(_ text: String) -> String {
        var result = text.replacingOccurrences(of: "<system-reminder>[\\s\\S]*?</system-reminder>",
                                               with: "", options: .regularExpression)
        result = result.replacingOccurrences(of: "<command-name>[\\s\\S]*?</command-name>",
                                             with: "", options: .regularExpression)
        return result
    }

    private static func summary(_ value: Any?) -> String {
        guard let value else { return "" }
        let text: String
        if let string = value as? String {
            text = string
        } else if let data = try? JSONSerialization.data(withJSONObject: value),
                  let json = String(data: data, encoding: .utf8) {
            text = json
        } else {
            text = "\(value)"
        }
        let flat = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return flat.count > 240 ? String(flat.prefix(240)) + "…" : flat
    }

    private static func date(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }

    private static func stamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}

// MARK: - Which agent each conversation is on

/// One conversation, and the session it currently lives in on each agent.
///
/// Switching is a handoff: the turns the other side has not seen yet are
/// appended to it. `shared` is how many turns both sides have — the first
/// `shared` turns of either transcript are the same conversation.
struct AgentConversation: Codable, Identifiable {
    var claudeID: String
    var openCodeID: String? = nil
    var cwd: String
    var title: String
    /// "claude" or "opencode".
    var current: String
    var shared: Int
    var updated: Date

    var id: String { claudeID }
    var currentAgent: ChatAgent {
        switch current {
        case "opencode": return .opencode
        default: return .claude
        }
    }

    /// The id of the session on the current agent.
    var currentID: String? {
        switch currentAgent {
        case .opencode: return openCodeID
        default: return claudeID
        }
    }
}

final class AgentLinks: ObservableObject {
    static let shared = AgentLinks()

    private static let key = "agentConversations"
    @Published private(set) var conversations: [AgentConversation] = []

    init() { load() }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: Self.key),
              let list = try? JSONDecoder().decode([AgentConversation].self, from: data) else { return }
        conversations = list
    }

    /// The conversions run off the main thread; the published list must not
    /// change there.
    private func mutateOnMain(_ block: () -> Void) {
        if Thread.isMainThread { block() } else { DispatchQueue.main.sync(execute: block) }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(conversations) {
            UserDefaults.standard.set(data, forKey: Self.key)
        }
    }

    func conversation(forClaude id: String) -> AgentConversation? {
        conversations.first { $0.claudeID == id }
    }

    /// Which agent clicking this conversation's row should open.
    func currentAgent(forClaude id: String) -> ChatAgent {
        conversation(forClaude: id)?.currentAgent ?? .claude
    }

    // MARK: Switching

    /// Keep Claude's transcript as the stable logical identity. Remote agents
    /// receive a fresh history on handoff; only their new messages are brought
    /// back into that transcript. No live database or rollout is rewritten.
    func handOver(claudeID: String, cwd: String, title: String,
                  to target: ChatAgent) -> Result<String, AgentLinkError> {
        var snapshot: AgentConversation?
        mutateOnMain { snapshot = self.conversation(forClaude: claudeID) }
        var conversation = snapshot ?? AgentConversation(claudeID: claudeID, cwd: cwd,
            title: title, current: "claude", shared: 0, updated: Date())
        let source = conversation.currentAgent
        if source == target, let id = conversation.currentID { return .success(id) }
        let url = ClaudeTranscript.existingURL(sessionID: claudeID, cwd: cwd)
            ?? ClaudeTranscript.url(sessionID: claudeID, cwd: cwd)
        let original = ClaudeTranscript.read(url)
        var added: [TranscriptTurn] = []
        do {
            switch source {
            case .opencode:
                guard let id = conversation.openCodeID else {
                    throw AgentLinkError(message: "The OpenCode session could not be found.")
                }
                let turns = try OpenCodeTranscript.read(sessionID: id)
                guard turns.count >= conversation.shared else {
                    throw AgentLinkError(message: "OpenCode history is shorter than the last handoff. Kept the current agent to avoid losing messages.")
                }
                added = Array(turns.dropFirst(conversation.shared))
            case .claude: break
            case .cursor:
                throw AgentLinkError(message: "Cursor handoff is not supported.")
            }
            let merged = original + added
            guard !merged.isEmpty else {
                throw AgentLinkError(message: "This conversation has nothing to hand over yet.")
            }
            let id: String
            switch target {
            case .opencode:
                id = try OpenCodeTranscript.create(turns: merged, cwd: cwd, title: title)
                conversation.openCodeID = id
                conversation.current = "opencode"
            case .claude:
                id = claudeID
                conversation.current = "claude"
            case .cursor:
                throw AgentLinkError(message: "Cursor handoff is not supported.")
            }
            if !added.isEmpty {
                guard ClaudeTranscript.append(added, to: url, sessionID: claudeID, cwd: cwd) != nil else {
                    throw AgentLinkError(message: "Could not save the handed-over messages to Claude history.")
                }
            }
            conversation.shared = merged.count
            conversation.title = title
            conversation.updated = Date()
            let updated = conversation
            mutateOnMain {
                self.conversations.removeAll { $0.claudeID == claudeID }
                self.conversations.append(updated)
                self.save()
            }
            return .success(id)
        } catch let error as AgentLinkError {
            return .failure(error)
        } catch {
            return .failure(AgentLinkError(message: "Could not hand over the conversation: \(error.localizedDescription)"))
        }
    }
}
