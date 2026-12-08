import AppKit

/// Optional editor integration; ClaudeHub does not manage Cursor agent chats.
enum CursorEditor {
    static let applicationURL =
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.todesktop.230313mzl4w4u92")

    static func open(_ path: String) {
        guard let applicationURL else { return }
        NSWorkspace.shared.open(
            [URL(fileURLWithPath: path)],
            withApplicationAt: applicationURL,
            configuration: NSWorkspace.OpenConfiguration()
        )
    }
}
