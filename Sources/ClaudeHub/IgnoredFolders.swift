import AppKit

/// Folders whose sessions the sidebar leaves out — scratch work under /tmp,
/// where nobody wants a row of one-question sessions.
///
/// Stored as a newline-separated string so `@AppStorage` can watch it: the
/// sidebar redraws as soon as the list is edited. Sessions are only hidden,
/// not deleted; their transcripts stay on disk and still resume.
enum IgnoredFolders {
    static let key = "ignoredSessionFolders"

    static let defaults = ["/tmp", "/private/tmp", "~/tmp"]
    static let defaultsText = defaults.joined(separator: "\n")

    /// A folder is ignored, along with everything under it.
    static func matches(_ path: String, in text: String) -> Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let target = trim(path)
        for entry in parse(text) {
            var folder = trim(entry)
            if folder.hasPrefix("~") { folder = home + folder.dropFirst() }
            guard !folder.isEmpty else { continue }
            if target == folder || target.hasPrefix(folder + "/") { return true }
        }
        return false
    }

    static func parse(_ text: String) -> [String] {
        text.split(whereSeparator: { $0 == "\n" || $0 == "," })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// "~/tmp/" and "~/tmp" are the same folder; a lone "/" stays as it is.
    private static func trim(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespaces)
        guard trimmed.count > 1, trimmed.hasSuffix("/") else { return trimmed }
        return String(trimmed.dropLast())
    }

    /// View → Ignored Folders…: edit the list, one folder per line.
    static func prompt() {
        let alert = NSAlert()
        alert.messageText = "Ignored Folders"
        alert.informativeText = """
        Sessions started in these folders, or anywhere inside them, are left \
        out of the sidebar. One folder per line; ~ is your home folder. An \
        empty list shows everything. They are only hidden — their \
        transcripts stay on disk and still resume.
        """
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 340, height: 96))
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 340, height: 96))
        text.string = UserDefaults.standard.string(forKey: key) ?? defaultsText
        text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        text.isAutomaticQuoteSubstitutionEnabled = false
        scroll.documentView = text
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        alert.accessoryView = scroll
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = text
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        UserDefaults.standard.set(parse(text.string).joined(separator: "\n"), forKey: key)
    }
}
