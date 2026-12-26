import AppKit

/// The ways a conversation can be started: a name and the command that runs
/// instead of `claude`, e.g. `DeepSeek Pro = run-claude-deepseek-v4 --model pro`.
///
/// Every command is called with `--resume <id>` or `--session-id <id>`
/// appended, so it has to pass its arguments on to claude ("$@"). An empty
/// command, or plain `claude`, runs the bundled-path claude directly.
struct LaunchProfile: Identifiable, Hashable {
    let name: String
    let command: String

    var id: String { name }

    /// Stable model labels, independent of how the user names a profile.
    var badge: String {
        let command = command.lowercased()
        let label = name.lowercased()
        let deepseekModel = command.range(
            of: "--ext-model(?:=|\\s+)[\"']?(?:flash|pro)(?:[\"']?(?:\\s|$))",
            options: .regularExpression) != nil
        let deepseekProvider = command.range(
            of: "--ext-provider(?:=|\\s+)[\"']?(?:deepseek|siliconflow|openrouter)",
            options: .regularExpression) != nil
        guard command.contains("deepseek") || label.contains("deepseek")
                || deepseekModel || deepseekProvider else { return "CL" }
        // An explicit model argument wins over the profile's display name.
        for (model, badge) in [("pro", "DP"), ("flash", "DF")] {
            let pattern = "(?:--ext-model|--model)(?:=|\\s+)[\"']?[^\\s\"']*"
                + model + "(?:[\"']?(?:\\s|$))"
            if command.range(of: pattern, options: .regularExpression) != nil { return badge }
        }
        // The DeepSeek wrapper defaults to Flash when --model is omitted.
        let words = label.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        return words.contains("pro") || label.hasSuffix("deepseekpro") ? "DP" : "DF"
    }
}

enum LaunchProfiles {
    /// "Name = command", one per line.
    static let key = "launchProfiles"
    /// Name of the profile new and resumed sessions use unless told otherwise.
    static let defaultKey = "defaultLaunchProfile"
    /// Session id → profile name it was last started with on purpose.
    private static let perSessionKey = "sessionLaunchProfiles"

    /// Before profiles there was one Launch Command; it becomes the first one.
    private static var initialText: String {
        let legacy = (UserDefaults.standard.string(forKey: TerminalManager.launchCommandKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return "Default = \(legacy.isEmpty ? "claude" : legacy)"
    }

    static var text: String {
        UserDefaults.standard.string(forKey: key) ?? initialText
    }

    static var all: [LaunchProfile] { parse(text) }

    static func parse(_ text: String) -> [LaunchProfile] {
        var seen = Set<String>()
        return text.split(separator: "\n").compactMap { line in
            let line = line.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#"),
                  let eq = line.firstIndex(of: "=") else { return nil }
            let name = line[..<eq].trimmingCharacters(in: .whitespaces)
            let command = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, seen.insert(name).inserted else { return nil }
            return LaunchProfile(name: name, command: command)
        }
    }

    static func named(_ name: String?) -> LaunchProfile? {
        guard let name else { return nil }
        return all.first { $0.name == name }
    }

    /// The chosen default, or the first profile when it has gone.
    static var defaultProfile: LaunchProfile? {
        named(UserDefaults.standard.string(forKey: defaultKey)) ?? all.first
    }

    /// The profile normal resume/takeover uses: the first one without an
    /// explicit --ext-* choice (i.e. `Auto = run-claude`), falling back to
    /// the default profile.
    static var autoProfileName: String? {
        all.first { !$0.command.contains("--ext-") }?.name ?? defaultProfile?.name
    }

    /// What a tab asking for `name` runs: that profile, or the default.
    static func resolve(_ name: String?) -> LaunchProfile? {
        named(name) ?? defaultProfile
    }

    // MARK: Per session

    static func remembered(for sessionID: String) -> String? {
        let map = UserDefaults.standard.dictionary(forKey: perSessionKey) as? [String: String]
        return map?[sessionID].flatMap { named($0)?.name }
    }

    static func remember(_ name: String, for sessionID: String) {
        var map = UserDefaults.standard.dictionary(forKey: perSessionKey) as? [String: String] ?? [:]
        map[sessionID] = name
        UserDefaults.standard.set(map, forKey: perSessionKey)
    }

    // MARK: Editing

    /// Claude → Edit Launch Commands…
    static func prompt() {
        let alert = NSAlert()
        alert.messageText = "Launch Commands"
        alert.informativeText = """
        One per line: Name = command. Each runs instead of `claude`, e.g. a \
        shell function from ~/.shrc, and is called with --resume <id> or \
        --session-id <id> appended, so it must pass its arguments on to \
        claude ("$@"). Pick the default under Claude → Launch With; pick \
        another for one session from its right-click menu.
        """
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 460, height: 120))
        let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 460, height: 120))
        field.string = text
        field.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        field.isAutomaticQuoteSubstitutionEnabled = false
        field.isAutomaticDashSubstitutionEnabled = false
        scroll.documentView = field
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        alert.accessoryView = scroll
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let profiles = parse(field.string)
        let saved = profiles.map { "\($0.name) = \($0.command)" }.joined(separator: "\n")
        UserDefaults.standard.set(saved, forKey: key)
    }
}
