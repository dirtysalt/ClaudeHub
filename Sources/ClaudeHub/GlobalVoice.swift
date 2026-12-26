import AppKit
import ApplicationServices
import SwiftUI

/// System-wide voice input: the global hotkey works from any app, shows the
/// floating transcription card over whatever is in front, and pastes the final
/// text into the app that was focused when recording started. When ClaudeHub
/// itself is focused it stays in-app and types straight into the active tab.
@MainActor
final class VoiceCoordinator {
    static let shared = VoiceCoordinator()

    let model = VoiceInputModel()

    private enum Target {
        case local
        case external(NSRunningApplication)
    }

    private var target: Target = .local
    private var lastToggle = Date.distantPast
    private var askedAccessibility = false
    private let panel = GlobalVoicePanel()

    /// Set by ContentView: puts text into the active ClaudeHub terminal prompt,
    /// and swaps earlier live text for the final gpt-transcribe result.
    var localInsert: ((String) -> Void)?
    var localReplace: ((String, String) -> Void)?

    /// Live text already put into the target while the final pass runs.
    private var provisional: String?

    private init() {
        model.onCompletedText = { [weak self] text in
            self?.finished(text)
        }
        model.onErrorText = { [weak self] message in
            self?.failed(message)
        }
        model.onProvisionalText = { [weak self] text in
            self?.deliverProvisional(text)
        }
        model.onNoticeText = { [weak self] message in
            self?.notice(message)
        }
    }

    /// ⌃⌘M from anywhere, the toolbar mic, the floating mark and the menu all
    /// land here.
    func toggle() {
        let now = Date()
        // A Carbon hot key and a menu key equivalent can both fire for the
        // same press while ClaudeHub is frontmost.
        if now.timeIntervalSince(lastToggle) < 0.25 { return }
        lastToggle = now
        model.warmUp()
        if model.phase == .idle { provisional = nil }
        switch model.phase {
        case .recording:
            model.stopAndTranscribe()
        case .idle:
            start()
        case .transcribing:
            break
        }
    }

    private func start() {
        let front = NSWorkspace.shared.frontmostApplication
        if let front, front.bundleIdentifier != Bundle.main.bundleIdentifier {
            target = .external(front)
            model.deliversExternally = true
            if !AXIsProcessTrusted(), !askedAccessibility {
                askedAccessibility = true
                let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                _ = AXIsProcessTrustedWithOptions(options)
            }
            panel.show(model: model)
        } else {
            target = .local
            model.deliversExternally = false
            panel.hide()
        }
        model.startRecording()
    }

    /// Live realtime text goes in first, while the final gpt-transcribe pass
    /// is still running.
    private func deliverProvisional(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        provisional = trimmed
        switch target {
        case .local:
            localInsert?(trimmed)
        case .external(let app):
            deliverExternally(trimmed, to: app)
        }
    }

    private func finished(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch target {
        case .local:
            if let old = provisional {
                provisional = nil
                if !trimmed.isEmpty, trimmed != old {
                    if let localReplace {
                        localReplace(old, trimmed)
                    } else {
                        localInsert?(trimmed)
                    }
                }
            } else if !trimmed.isEmpty {
                localInsert?(trimmed)
            }
        case .external(let app):
            let old = provisional
            provisional = nil
            panel.hide()
            guard !trimmed.isEmpty else { break }
            if let old, old != trimmed {
                replaceExternally(old: old, new: trimmed, to: app)
            } else if old == nil {
                deliverExternally(trimmed, to: app)
            }
        }
        model.deliversExternally = false
    }

    private func failed(_ message: String) {
        if case .external = target {
            panel.hide()
            model.error = nil
            showAlert(title: "Voice input failed", message: message)
        }
        model.deliversExternally = false
    }

    private func notice(_ message: String) {
        if case .external = target {
            panel.hide()
            model.notice = nil
            showAlert(title: "Voice input", message: message)
        }
    }

    /// Backspaces over the live text that was pasted earlier, then pastes the
    /// final transcription.
    private func replaceExternally(old: String, new: String, to app: NSRunningApplication) {
        guard AXIsProcessTrusted() else {
            copyToClipboard(new)
            return
        }
        guard !old.contains("\n"), !new.contains("\n") else {
            copyToClipboard(new)
            return
        }
        let replace: () -> Void = { [weak self] in
            self?.sendBackspaces(count: old.count, thenPaste: new)
        }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processIdentifier {
            _ = app.activate(options: [.activateAllWindows])
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: replace)
        } else {
            replace()
        }
    }

    private func sendBackspaces(count: Int, thenPaste text: String) {
        guard let source = CGEventSource(stateID: .hidSystemState) else { return }
        let deleteKey: CGKeyCode = 51
        for _ in 0..<count {
            if let down = CGEvent(keyboardEventSource: source, virtualKey: deleteKey, keyDown: true) {
                down.post(tap: .cghidEventTap)
            }
            if let up = CGEvent(keyboardEventSource: source, virtualKey: deleteKey, keyDown: false) {
                up.post(tap: .cghidEventTap)
            }
            usleep(8_000)
        }
        usleep(60_000)
        paste(text)
    }

    // MARK: - Delivering to another app

    private func deliverExternally(_ text: String, to app: NSRunningApplication) {
        guard AXIsProcessTrusted() else {
            copyToClipboard(text)
            explainAccessibility()
            return
        }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processIdentifier {
            _ = app.activate(options: [.activateAllWindows])
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
                self?.paste(text)
            }
        } else {
            paste(text)
        }
    }

    /// Borrows the clipboard for one ⌘V, then puts what was there back.
    private func paste(_ text: String) {
        let pasteboard = NSPasteboard.general
        let saved: [[(NSPasteboard.PasteboardType, Data)]] = (pasteboard.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in
                item.data(forType: type).map { (type, $0) }
            }
        }
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        pasteboard.writeObjects([item])
        let ourChange = pasteboard.changeCount

        sendPasteKeystroke()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            guard pasteboard.changeCount == ourChange else { return }
            pasteboard.clearContents()
            let items: [NSPasteboardItem] = saved.map { pairs in
                let item = NSPasteboardItem()
                for (type, data) in pairs { item.setData(data, forType: type) }
                return item
            }
            if !items.isEmpty { pasteboard.writeObjects(items) }
        }
    }

    private func sendPasteKeystroke() {
        guard let source = CGEventSource(stateID: .hidSystemState) else { return }
        let key: CGKeyCode = 9     // V
        if let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true) {
            down.flags = .maskCommand
            down.post(tap: .cghidEventTap)
        }
        usleep(40_000)
        if let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false) {
            up.flags = .maskCommand
            up.post(tap: .cghidEventTap)
        }
    }

    private func copyToClipboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    private func explainAccessibility() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Allow Accessibility to paste voice input"
        alert.informativeText = """
            ClaudeHub needs Accessibility access to paste the transcription into the app you are using. \
            The text has been copied to the clipboard — press ⌘V to paste it now. Grant access in \
            System Settings → Privacy & Security → Accessibility to have it paste automatically next time.
            """
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Later")
        if alert.runModal() == .alertFirstButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    private func showAlert(title: String, message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}

/// The borderless, click-through panel that floats the voice card over other
/// apps without taking focus from them.
@MainActor
private final class GlobalVoicePanel {
    private var panel: NSPanel?

    func show(model: VoiceInputModel) {
        if panel == nil {
            let size = NSSize(width: 460, height: 460)
            let panel = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                                styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.ignoresMouseEvents = true
            panel.level = .floating
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            panel.hidesOnDeactivate = false
            panel.isReleasedWhenClosed = false
            let hosting = NSHostingView(rootView: GlobalVoiceHUD(model: model))
            hosting.frame = NSRect(origin: .zero, size: size)
            hosting.autoresizingMask = [.width, .height]
            panel.contentView = hosting
            self.panel = panel
        }
        position()
        panel?.orderFrontRegardless()
    }

    func hide() {
        panel?.orderOut(nil)
    }

    private func position() {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
            ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else { return }
        let size = NSSize(width: 460, height: 460)
        let visible = screen.visibleFrame
        let origin = NSPoint(x: visible.midX - size.width / 2, y: visible.minY + 72)
        panel?.setFrame(NSRect(origin: origin, size: size), display: true)
    }
}

/// The floating card itself, bottom-aligned in its transparent panel so it
/// grows upward as the transcription gets longer.
private struct GlobalVoiceHUD: View {
    @ObservedObject var model: VoiceInputModel

    var body: some View {
        VStack {
            Spacer(minLength: 0)
            VoiceTranscriptPreview(model: model)
                .padding(.bottom, 8)
        }
        .frame(width: 460, height: 460, alignment: .bottom)
        .allowsHitTesting(false)
    }
}

/// Double-tap Fn to toggle voice input from any app. Local flagsChanged
/// events work inside ClaudeHub; system-wide ones need Accessibility, which
/// pasting into other apps needs anyway. A tap that is held or combined with
/// another key (Fn+arrow, …) is ignored.
final class FnDoubleTapMonitor {
    private var localMonitor: Any?
    private var globalMonitor: Any?
    private var wasDown = false
    private var chorded = false
    private var fnDownAt: Date?
    private var lastTapAt = Date.distantPast
    private let handler: () -> Void

    init(handler: @escaping () -> Void) {
        self.handler = handler
    }

    func start() {
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] event in
            self?.handle(event)
            return event
        }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] event in
            self?.handle(event)
        }
    }

    deinit {
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
    }

    private func handle(_ event: NSEvent) {
        switch event.type {
        case .keyDown:
            if wasDown { chorded = true }
        case .flagsChanged:
            let fnDown = event.modifierFlags.contains(.function)
            if fnDown, !wasDown {
                wasDown = true
                chorded = !event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
                fnDownAt = Date()
            } else if !fnDown, wasDown {
                wasDown = false
                defer { fnDownAt = nil }
                guard !chorded, let start = fnDownAt,
                      Date().timeIntervalSince(start) < 0.4 else { return }
                let now = Date()
                if now.timeIntervalSince(lastTapAt) < 0.5 {
                    lastTapAt = .distantPast
                    DispatchQueue.main.async { [weak self] in self?.handler() }
                } else {
                    lastTapAt = now
                }
            } else if fnDown, wasDown {
                if !event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty {
                    chorded = true
                }
            }
        default:
            break
        }
    }
}
