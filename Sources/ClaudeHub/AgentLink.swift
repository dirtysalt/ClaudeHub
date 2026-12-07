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

// MARK: - Codex's rollouts

enum CodexTranscript {
    static var sessionsRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/sessions")
    }

    /// Codex is stricter about `session_meta` than about anything after it: a
    /// transcript only starts from the first line of one codex itself wrote.
    ///
    /// Codex's line shapes. The TUI draws its history from `event_msg`
    /// item_completed entries, not from the model-facing `response_item`
    /// messages, so a conversation written only as the latter resumes fine and
    /// shows nothing — both are written here.
    struct CodexTemplates {
        var meta: [String: Any]
        var userItem: [String: Any]?
        var userMessage: [String: Any]?
        var agentItem: [String: Any]?
        var assistantMessage: [String: Any]?
    }

    private static var cachedTemplates: CodexTemplates??

    private static var templates: CodexTemplates? {
        if let cached = cachedTemplates { return cached }
        let found = scanForTemplates()
        cachedTemplates = .some(found)
        return found
    }

    private static func scanForTemplates() -> CodexTemplates? {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: sessionsRoot, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        var rollouts: [URL] = []
        for year in files {
            let months = (try? FileManager.default.contentsOfDirectory(at: year, includingPropertiesForKeys: nil)) ?? []
            for month in months {
                let days = (try? FileManager.default.contentsOfDirectory(at: month, includingPropertiesForKeys: nil)) ?? []
                for day in days {
                    let names = (try? FileManager.default.contentsOfDirectory(at: day, includingPropertiesForKeys: nil)) ?? []
                    rollouts += names.filter { $0.pathExtension == "jsonl" && $0.lastPathComponent.hasPrefix("rollout-") }
                }
            }
        }
        guard !rollouts.isEmpty else { return nil }
        var found: CodexTemplates?
        for file in rollouts.sorted(by: { $0.path > $1.path }) {
            guard let pieces = shapes(in: file) else { continue }
            if var current = found {
                current.userItem = current.userItem ?? pieces.userItem
                current.userMessage = current.userMessage ?? pieces.userMessage
                current.agentItem = current.agentItem ?? pieces.agentItem
                current.assistantMessage = current.assistantMessage ?? pieces.assistantMessage
                found = current
            } else {
                found = pieces
            }
            if let found, found.userItem != nil, found.userMessage != nil,
               found.agentItem != nil, found.assistantMessage != nil { return found }
        }
        if let found, found.userItem != nil || found.userMessage != nil { return found }
        return nil
    }

    /// The line shapes as one rollout writes them.
    private static func shapes(in file: URL) -> CodexTemplates? {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        var meta: [String: Any]?
        var result: CodexTemplates?
        for line in text.split(separator: "\n").prefix(400) {
            guard let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let type = object["type"] as? String
            let payload = object["payload"] as? [String: Any]
            if type == "session_meta", meta == nil { meta = object }
            if result == nil, let meta { result = CodexTemplates(meta: meta) }
            guard var current = result else { continue }
            if type == "event_msg", payload?["type"] as? String == "item_completed",
               let item = payload?["item"] as? [String: Any] {
                switch item["type"] as? String {
                case "UserMessage": current.userItem = current.userItem ?? object
                case "AgentMessage": current.agentItem = current.agentItem ?? object
                default: break
                }
            }
            if type == "response_item", payload?["type"] as? String == "message" {
                switch payload?["role"] as? String {
                case "user": current.userMessage = current.userMessage ?? object
                case "assistant": current.assistantMessage = current.assistantMessage ?? object
                default: break
                }
            }
            result = current
        }
        return result
    }

    static var isAvailable: Bool {
        guard let templates else { return false }
        return templates.userItem != nil || templates.userMessage != nil
    }

    static func file(for sessionID: String) -> URL? {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: sessionsRoot, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        for year in files {
            let months = (try? FileManager.default.contentsOfDirectory(at: year, includingPropertiesForKeys: nil)) ?? []
            for month in months {
                let days = (try? FileManager.default.contentsOfDirectory(at: month, includingPropertiesForKeys: nil)) ?? []
                for day in days {
                    let names = (try? FileManager.default.contentsOfDirectory(at: day, includingPropertiesForKeys: nil)) ?? []
                    if let hit = names.first(where: { $0.lastPathComponent.hasSuffix(sessionID + ".jsonl") }) {
                        return hit
                    }
                }
            }
        }
        return nil
    }

    /// The turns codex's own record shows: event items when the rollout has
    /// them, the model-facing messages when it does not.
    static func read(sessionID: String) -> [TranscriptTurn] {
        guard let file = file(for: sessionID),
              let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
        func stampOf(_ object: [String: Any]) -> Date {
            (object["timestamp"] as? String).flatMap(date) ?? Date()
        }
        func body(of content: Any?) -> String {
            guard let blocks = content as? [[String: Any]] else { return "" }
            return blocks.compactMap { block -> String? in
                switch block["type"] as? String {
                case "text", "Text", "input_text", "output_text": return block["text"] as? String
                default: return nil
                }
            }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }

        var events: [TranscriptTurn] = []
        var messages: [TranscriptTurn] = []
        var toolLines: [String] = []
        for line in text.split(separator: "\n").dropFirst() {
            guard let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let payload = object["payload"] as? [String: Any] else { continue }
            switch (object["type"] as? String, payload["type"] as? String) {
            case ("event_msg", "item_completed"):
                guard let item = payload["item"] as? [String: Any] else { continue }
                let value = body(of: item["content"])
                guard !value.isEmpty else { continue }
                switch item["type"] as? String {
                case "UserMessage":
                    events.append(TranscriptTurn(role: .user, text: value, tools: [], at: stampOf(object)))
                case "AgentMessage":
                    events.append(TranscriptTurn(role: .assistant, text: value, tools: [], at: stampOf(object)))
                default:
                    break
                }
            case ("response_item", "message"):
                let role = payload["role"] as? String
                guard role == "user" || role == "assistant" else { continue }
                let value = body(of: payload["content"])
                guard !value.isEmpty else { continue }
                messages.append(TranscriptTurn(role: role == "user" ? .user : .assistant,
                                               text: value, tools: [], at: stampOf(object)))
            case ("response_item", "custom_tool_call"):
                toolLines.append("→ \(payload["name"] as? String ?? "tool"): \(short(payload["input"]))")
            case ("response_item", "custom_tool_call_output"):
                toolLines.append("← \(short(payload["output"]))")
            default:
                continue
            }
        }
        var turns = events.isEmpty ? messages : events
        if !toolLines.isEmpty, let last = turns.lastIndex(where: { $0.role == .assistant }) {
            turns[last].tools += toolLines
        }
        return turns
    }

    /// A rollout codex will resume and show: `session_meta` from a real one,
    /// then each turn as the pair codex writes — an event item for the TUI and
    /// a model-facing message for the next request.
    static func create(turns: [TranscriptTurn], cwd: String, title: String) -> String? {
        guard let templates, templates.userItem != nil || templates.userMessage != nil else { return nil }
        let id = UUID().uuidString.lowercased()
        let now = Date()
        var meta = templates.meta
        meta["timestamp"] = stamp(now)
        if var payload = meta["payload"] as? [String: Any] {
            payload["id"] = id
            payload["session_id"] = id
            payload["timestamp"] = stamp(now)
            payload["cwd"] = cwd
            payload["runtime_workspace_roots"] = [cwd]
            payload["account_scoped"] = false
            payload.removeValue(forKey: "creator_user_id")
            payload.removeValue(forKey: "creator_account_id")
            payload.removeValue(forKey: "git")
            meta["payload"] = payload
        }
        var lines = [json(meta)]
        lines += turnLines(turns, sessionID: id, startingAt: 1, using: templates)
        let day = dayFolder(now)
        try? FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        let name = "rollout-\(fileStamp(now))-\(id).jsonl"
        guard let data = (lines.joined(separator: "\n") + "\n").data(using: .utf8) else { return nil }
        do {
            try data.write(to: day.appendingPathComponent(name), options: .atomic)
        } catch {
            return nil
        }
        addToIndex(id: id, title: title)
        return id
    }

    static func append(_ turns: [TranscriptTurn], to sessionID: String) {
        guard !turns.isEmpty, let file = file(for: sessionID),
              let shapes = shapes(in: file) else { return }
        let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        let ordinal = text.split(separator: "\n").count
        let lines = turnLines(turns, sessionID: sessionID, startingAt: ordinal, using: shapes)
        guard !lines.isEmpty, let handle = try? FileHandle(forWritingTo: file) else { return }
        handle.seekToEndOfFile()
        handle.write(Data((lines.joined(separator: "\n") + "\n").utf8))
        try? handle.close()
    }

    /// Rewrites a rollout in place from a full turn list — used when codex has
    /// gained turns *and* the file's line shapes are old or incomplete (a
    /// rollout written only as model-facing messages resumes but shows no
    /// history).
    @discardableResult
    static func rewrite(sessionID: String, turns: [TranscriptTurn]) -> Bool {
        guard let file = file(for: sessionID),
              let text = try? String(contentsOf: file, encoding: .utf8),
              let first = text.split(separator: "\n").first,
              let data = first.data(using: .utf8),
              var meta = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              var shapes = shapes(in: file) else { return false }
        // A file from an older version of this code may have only some of the
        // line shapes; the rest come from any real rollout.
        if let known = templates {
            shapes.userItem = shapes.userItem ?? known.userItem
            shapes.userMessage = shapes.userMessage ?? known.userMessage
            shapes.agentItem = shapes.agentItem ?? known.agentItem
            shapes.assistantMessage = shapes.assistantMessage ?? known.assistantMessage
        }
        meta["timestamp"] = stamp(Date())
        if var payload = meta["payload"] as? [String: Any] {
            payload["timestamp"] = stamp(Date())
            // Keep the id, so codex still knows this thread.
            payload["id"] = sessionID
            payload["session_id"] = sessionID
            meta["payload"] = payload
        }
        var lines = [json(meta)]
        lines += turnLines(turns, sessionID: sessionID, startingAt: 1, using: shapes)
        guard let output = (lines.joined(separator: "\n") + "\n").data(using: .utf8) else { return false }
        do {
            try output.write(to: file, options: .atomic)
        } catch {
            return false
        }
        return true
    }

    private static func turnLines(_ turns: [TranscriptTurn],
                                  sessionID: String,
                                  startingAt ordinal: Int,
                                  using templates: CodexTemplates) -> [String] {
        var lines: [String] = []
        var index = ordinal
        var turnID: String?
        var turnStartedAt = 0
        var lastTimestamp = ""
        func event(_ payload: [String: Any], timestamp: String) {
            lines.append(json(["timestamp": timestamp, "ordinal": index,
                               "type": "event_msg", "payload": payload]))
            index += 1
        }
        func finishTurn() {
            guard let turnID else { return }
            event(["type": "task_complete", "turn_id": turnID, "root_turn_id": turnID,
                   "started_at": turnStartedAt, "completed_at": turnStartedAt,
                   "duration_ms": 0], timestamp: lastTimestamp)
        }
        for turn in turns {
            if turnID == nil || turn.role == .user {
                finishTurn()
                let nextID = UUID().uuidString.lowercased()
                turnID = nextID
                turnStartedAt = Int(turn.at.timeIntervalSince1970)
                event(["type": "task_started", "turn_id": nextID, "root_turn_id": nextID,
                       "started_at": turnStartedAt, "collaboration_mode_kind": "default",
                       "turn_attribution": ["turn_id": nextID, "root_turn_id": nextID,
                                            "turn_trigger": "user"]], timestamp: stamp(turn.at))
            }
            lastTimestamp = stamp(turn.at)
            let id = UUID().uuidString.lowercased()
            let timestamp = stamp(turn.at)
            func emit(_ template: [String: Any], _ mutate: (inout [String: Any]) -> Void) {
                var object = template
                object["timestamp"] = timestamp
                object["ordinal"] = index
                var payload = object["payload"] as? [String: Any] ?? [:]
                mutate(&payload)
                if object["type"] as? String == "event_msg" {
                    payload["thread_id"] = sessionID
                    payload["turn_id"] = turnID
                    payload["started_at_ms"] = Int(turn.at.timeIntervalSince1970 * 1000)
                    payload["completed_at_ms"] = Int(turn.at.timeIntervalSince1970 * 1000)
                }
                object["payload"] = payload
                lines.append(json(object))
                index += 1
            }
            if turn.role == .user {
                if let template = templates.userItem {
                    emit(template) { payload in
                        var item = payload["item"] as? [String: Any] ?? [:]
                        item["id"] = id
                        item["content"] = [["type": "text", "text": turn.body]]
                        payload["item"] = item
                    }
                }
                if let template = templates.userMessage {
                    emit(template) { payload in
                        payload["id"] = "msg_\(id)"
                        payload["content"] = [["type": "input_text", "text": turn.body]]
                    }
                }
            } else {
                if let template = templates.agentItem {
                    emit(template) { payload in
                        var item = payload["item"] as? [String: Any] ?? [:]
                        item["id"] = "msg_\(id)"
                        item["content"] = [["type": "Text", "text": turn.body]]
                        payload["item"] = item
                    }
                }
                if let template = templates.assistantMessage {
                    emit(template) { payload in
                        payload["id"] = "msg_\(id)"
                        payload["content"] = [["type": "output_text", "text": turn.body]]
                    }
                }
            }
        }
        finishTurn()
        return lines
    }

    private static func addToIndex(id: String, title: String) {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/session_index.jsonl")
        let entry: [String: Any] = ["id": id, "thread_name": title, "updated_at": stamp(Date())]
        guard let data = (json(entry) + "\n").data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: url, options: .atomic)
        }
    }

    private static func flatten(_ content: Any?) -> String {
        guard let blocks = content as? [[String: Any]] else { return "" }
        return blocks.compactMap { block -> String? in
            switch block["type"] as? String {
            case "text", "input_text", "output_text": return block["text"] as? String
            default: return nil
            }
        }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func short(_ value: Any?) -> String {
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

    private static func json(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }

    private static func dayFolder(_ date: Date) -> URL {
        let parts = stamp(date).prefix(10).split(separator: "-").map(String.init)
        return sessionsRoot.appendingPathComponent(parts[0])
            .appendingPathComponent(parts[1]).appendingPathComponent(parts[2])
    }

    /// rollout-2026-12-05T19-02-01-<id>.jsonl
    private static func fileStamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd'T'HH-mm-ss"
        return formatter.string(from: date)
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
    var codexID: String?
    var openCodeID: String? = nil
    var cwd: String
    var title: String
    /// "claude", "codex", or "opencode".
    var current: String
    var shared: Int
    var updated: Date

    var id: String { claudeID }
    var currentAgent: ChatAgent {
        switch current {
        case "codex": return .codex
        case "opencode": return .opencode
        default: return .claude
        }
    }

    /// The id of the session on the current agent.
    var currentID: String? {
        switch currentAgent {
        case .codex: return codexID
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

    func conversation(forCodex id: String) -> AgentConversation? {
        conversations.first { $0.codexID == id }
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
            case .codex:
                guard let id = conversation.codexID, CodexTranscript.file(for: id) != nil else {
                    throw AgentLinkError(message: "The Codex transcript could not be found.")
                }
                let turns = CodexTranscript.read(sessionID: id)
                guard turns.count >= conversation.shared else {
                    throw AgentLinkError(message: "Codex history is shorter than the last handoff. Kept the current agent to avoid losing messages.")
                }
                added = Array(turns.dropFirst(conversation.shared))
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
            case .codex:
                guard let next = CodexTranscript.create(turns: merged, cwd: cwd, title: title) else {
                    throw AgentLinkError(message: "Could not create Codex history. Start Codex once in a terminal, then try again.")
                }
                id = next
                conversation.codexID = id
                conversation.current = "codex"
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
