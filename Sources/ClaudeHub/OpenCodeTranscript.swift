import Foundation

/// Use OpenCode's supported import/export commands instead of writing its DB.
/// The v2 export carries both the UI history and the model's messages.
enum OpenCodeTranscript {
    static var executable: String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["/opt/homebrew/bin/opencode", "/usr/local/bin/opencode",
                "\(home)/.local/bin/opencode", "\(home)/.opencode/bin/opencode",
                "\(home)/.bun/bin/opencode", "\(home)/utils/npm/global/bin/opencode"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func read(sessionID: String) throws -> [TranscriptTurn] {
        let data = try run(["session", "export", sessionID])
        guard let export = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let messages = export["messages"] as? [[String: Any]] else {
            throw AgentLinkError(message: "OpenCode returned an unsupported session format.")
        }
        if let info = export["info"] as? [String: Any],
           let time = info["time"] as? [String: Any],
           let busy = time["busy"] as? Double,
           busy > (time["idle"] as? Double ?? 0) {
            throw AgentLinkError(message: "OpenCode is still working. Wait for its reply to finish before switching agents.")
        }
        return messages.compactMap { message in
            let type = message["type"] as? String
            guard type == "user" || type == "assistant" else { return nil }
            let time = message["time"] as? [String: Any]
            let at = Date(timeIntervalSince1970: (time?["created"] as? Double ?? 0) / 1000)
            var tools: [String] = []
            var text = message["text"] as? String ?? ""
            for part in message["content"] as? [[String: Any]] ?? [] {
                if part["type"] as? String == "text" {
                    text += (text.isEmpty ? "" : "\n") + (part["text"] as? String ?? "")
                } else if part["type"] as? String == "tool" {
                    let state = part["state"] as? [String: Any] ?? [:]
                    tools.append("→ \(part["name"] as? String ?? "tool"): \(describe(state["input"]))")
                    for output in state["content"] as? [[String: Any]] ?? [] {
                        if let value = output["text"] as? String { tools.append("← \(value)") }
                    }
                }
            }
            guard !text.isEmpty || !tools.isEmpty else { return nil }
            return TranscriptTurn(role: type == "user" ? .user : .assistant,
                                  text: text, tools: tools, at: at)
        }
    }

    static func create(turns: [TranscriptTurn], cwd: String, title: String) throws -> String {
        let model = try configuredModel(cwd: cwd)
        let id = "ses_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let now = Date().timeIntervalSince1970 * 1000
        let tokens: [String: Any] = ["input": 0, "output": 0, "reasoning": 0,
                                     "cache": ["read": 0, "write": 0]]
        let messages: [[String: Any]] = turns.map { turn in
            let timestamp = turn.at.timeIntervalSince1970 * 1000
            var message: [String: Any] = [
                "id": "msg_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
                "type": turn.role == .user ? "user" : "assistant",
                "time": ["created": timestamp],
            ]
            if turn.role == .user {
                message["text"] = turn.body
                message["files"] = [String]()
            } else {
                message["agent"] = "build"
                message["model"] = model
                message["time"] = ["created": timestamp, "completed": timestamp]
                message["content"] = [["type": "text", "text": turn.body]]
                message["finish"] = "stop"
                message["cost"] = 0
                message["tokens"] = tokens
            }
            return message
        }
        let export: [String: Any] = [
            "info": ["id": id, "projectID": "global", "title": title,
                     "location": ["directory": cwd], "model": model,
                     "cost": 0, "tokens": tokens, "time": ["created": now, "updated": now]],
            "messages": messages,
        ]
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("tmp/claudehub-handoffs")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let file = folder.appendingPathComponent(id + ".json")
        try JSONSerialization.data(withJSONObject: export).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        _ = try run(["session", "import", file.path, "--directory", cwd])
        // Verify what the CLI actually stored before changing the active agent.
        let restored = try read(sessionID: id)
        guard restored.map(\.body) == turns.map(\.body),
              restored.map(\.role) == turns.map(\.role) else {
            throw AgentLinkError(message: "OpenCode did not restore the full conversation. The current agent was kept.")
        }
        return id
    }

    /// OpenCode v2 exposes resolved configuration documents, in precedence order.
    /// Copy only the model reference, never provider credentials or MCP config.
    private static func configuredModel(cwd: String) throws -> [String: Any] {
        let data = try run(["api", "GET", "/api/config"], cwd: cwd)
        let object = try JSONSerialization.jsonObject(with: data)
        let documents = object as? [[String: Any]]
            ?? (object as? [String: Any])?["data"] as? [[String: Any]] ?? []
        for document in documents.reversed() {
            guard let info = document["info"] as? [String: Any],
                  let model = info["model"] as? [String: Any],
                  let provider = model["providerID"] as? String,
                  let name = model["model"] as? String else { continue }
            return ["providerID": provider, "id": name]
        }
        throw AgentLinkError(message: "Choose a default model in OpenCode before handing over a conversation.")
    }

    private static func run(_ arguments: [String], cwd: String? = nil) throws -> Data {
        guard let executable else { throw AgentLinkError(message: "OpenCode is not installed.") }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let cwd { process.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 45, execute: timeout)
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        timeout.cancel()
        guard process.terminationStatus == 0 else {
            throw AgentLinkError(message: "OpenCode \(arguments.first ?? "command") failed. Check that OpenCode starts in your terminal and its service is available.")
        }
        return data
    }

    private static func describe(_ value: Any?) -> String {
        guard let value else { return "" }
        if let text = value as? String { return text }
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value) else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }
}
