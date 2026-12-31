import ApplicationServices
import Carbon.HIToolbox
import SwiftUI
import UserNotifications

extension Notification.Name {
    /// Menu → "New Session in Folder…": the folder picker lives in the window
    /// that has the tabs, so the command just asks for it.
    static let newClaudeSessionInFolder = Notification.Name("ClaudeHub.newSessionInFolder")
    /// Menu → "Delete Session": acted on by the window holding the selection.
    static let deleteSelectedSession = Notification.Name("ClaudeHub.deleteSelectedSession")
    static let showMCPManager = Notification.Name("ClaudeHub.showMCPManager")
    static let splitActiveTab = Notification.Name("ClaudeHub.splitActiveTab")
    /// ⌘F, ⌘G, ⇧⌘G — find in the tab you are looking at.
    static let findInTab = Notification.Name("ClaudeHub.findInTab")
    static let findNextMatch = Notification.Name("ClaudeHub.findNextMatch")
    static let findPreviousMatch = Notification.Name("ClaudeHub.findPreviousMatch")
    /// The account sessions run as changed, so the limits belong to someone else now.
    static let activeAccountChanged = Notification.Name("ClaudeHub.activeAccountChanged")
    /// A notification banner was clicked: bring that session forward.
    static let focusTab = Notification.Name("ClaudeHub.focusTab")
    static let toggleSidebar = Notification.Name("ClaudeHub.toggleSidebar")
    static let toggleTerminalPanel = Notification.Name("ClaudeHub.toggleTerminalPanel")
    /// ⌘P: search the open tabs and jump to one.
    static let showQuickSwitcher = Notification.Name("ClaudeHub.showQuickSwitcher")
    /// ⌃⌘M: open the voice input box and start/stop recording.
    static let showVoiceInput = Notification.Name("ClaudeHub.showVoiceInput")
}

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    /// ⌃⌘M lives here as a Carbon hot key so it works from any app, not only
    /// while ClaudeHub is frontmost.
    private var voiceHotKey: EventHotKeyRef?
    private var voiceHotKeyHandler: EventHandlerRef?
    private var fnMonitor: FnDoubleTapMonitor?

    func applicationDidFinishLaunching(_ notification: Notification) {
        registerVoiceHotKey()
        let monitor = FnDoubleTapMonitor {
            DispatchQueue.main.async {
                Task { @MainActor in VoiceCoordinator.shared.toggle() }
            }
        }
        monitor.start()
        fnMonitor = monitor
        if !AXIsProcessTrusted(),
           !UserDefaults.standard.bool(forKey: "voiceAccessibilityPrompted") {
            UserDefaults.standard.set(true, forKey: "voiceAccessibilityPrompted")
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
        }
        // Asked for once, and only used for "your session finished while you
        // were elsewhere" — declined is a perfectly good answer, the dot in the
        // sidebar and the count on the icon say the same thing.
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .badge]) { _, _ in }
    }

    private func registerVoiceHotKey() {
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                      eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ -> OSStatus in
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject),
                              EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &id)
            guard id.signature == 0x43485656 else { return noErr }
            DispatchQueue.main.async {
                Task { @MainActor in VoiceCoordinator.shared.toggle() }
            }
            return noErr
        }, 1, &eventType, nil, &voiceHotKeyHandler)

        let hotKeyID = EventHotKeyID(signature: 0x43485656, id: 1)
        RegisterEventHotKey(UInt32(kVK_ANSI_M), UInt32(cmdKey | controlKey),
                            hotKeyID, GetApplicationEventTarget(), 0, &voiceHotKey)
    }

    /// Clicking the banner opens the session it came from.
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completion: @escaping () -> Void) {
        if let tab = response.notification.request.content.userInfo["tab"] as? String {
            NSApp.activate(ignoringOtherApps: true)
            NotificationCenter.default.post(name: .focusTab, object: tab)
        }
        completion()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // A restart mid-flight may be borrowing the clipboard to hand a session
        // back its image; quitting is the one thing that would leave it there.
        TerminalManager.shared.releaseBorrowedClipboard()
        let running = TerminalManager.shared.runningCount
        guard running > 0 else { return .terminateNow }

        let alert = NSAlert()
        alert.messageText = running == 1
            ? "1 terminal is still running"
            : "\(running) terminals are still running"
        alert.informativeText = "Quitting ClaudeHub ends these processes. Claude sessions can be resumed later from the sidebar."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }
}

@main
struct ClaudeHubApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var store = SessionStore()
    @StateObject private var tabs = TabsModel()
    @StateObject private var accounts = AccountStore()
    @StateObject private var usage = UsageStore()
    @StateObject private var git = GitStore()
    @AppStorage(AppAppearance.key) private var appearance = AppAppearance.system.rawValue
    @AppStorage(DroppableTerminalView.copyOnSelectKey) private var copyOnSelect = true
    @AppStorage(TabsModel.reopenTabsKey) private var reopenTabs = true
    // Both watched so the Launch With menu follows edits and choices.
    @AppStorage(LaunchProfiles.key) private var launchProfilesText = ""
    @AppStorage(LaunchProfiles.defaultKey) private var defaultLaunchProfile = ""
    @AppStorage(TerminalManager.metalRendererKey) private var useMetal = false
    @AppStorage(SidebarOrder.key) private var sidebarOrder = SidebarOrder.fixed.rawValue
    @AppStorage(DarkTerminalScheme.key) private var darkScheme = DarkTerminalScheme.vsCode.rawValue
    @AppStorage(LightTerminalScheme.key) private var lightScheme = LightTerminalScheme.white.rawValue
    @AppStorage(QuotaCommandStore.refreshIntervalKey) private var quotaRefreshInterval = 5
    @AppStorage(VoiceDictationSettings.liveProviderKey) private var voiceLiveProvider = VoiceLiveProvider.local.rawValue
    @AppStorage(VoiceDictationSettings.finalProviderKey) private var voiceFinalProvider = VoiceFinalTranscribeProvider.openAI.rawValue
    @AppStorage(ControlServer.enabledKey) private var controlSocket = false
    @AppStorage(VoiceDictationSettings.localPolishModelKey) private var voiceLocalPolishModel = VoiceLocalPolishProvider.none.rawValue

    init() {
        AppAppearance.apply(UserDefaults.standard.string(forKey: AppAppearance.key)
                            ?? AppAppearance.system.rawValue)
    }

    var body: some Scene {
        WindowGroup(id: "main") {
            ContentView()
                .environmentObject(store)
                .environmentObject(tabs)
                .environmentObject(accounts)
                .environmentObject(usage)
                .environmentObject(git)
        }
        .defaultSize(width: 1200, height: 760)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { UpdateChecker.shared.check() }
                Button("Restart ClaudeHub") { AppRestart.restart() }
                    .keyboardShortcut("r", modifiers: [.command, .control])
            }
            CommandGroup(replacing: .newItem) {
                NewItemCommands(store: store, tabs: tabs)
            }
            CommandGroup(after: .pasteboard) {
                Divider()
                Button("Find…") {
                    NotificationCenter.default.post(name: .findInTab, object: nil)
                }
                .keyboardShortcut("f", modifiers: .command)
                Button("Find Next") {
                    NotificationCenter.default.post(name: .findNextMatch, object: nil)
                }
                .keyboardShortcut("g", modifiers: .command)
                Button("Find Previous") {
                    NotificationCenter.default.post(name: .findPreviousMatch, object: nil)
                }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                Divider()
                Button("MCP Servers…") {
                    NotificationCenter.default.post(name: .showMCPManager, object: nil)
                }
                Divider()
                Button("Delete Session…") {
                    NotificationCenter.default.post(name: .deleteSelectedSession, object: nil)
                }
                .keyboardShortcut(.delete, modifiers: .command)
            }
            CommandGroup(after: .sidebar) {
                Button("Show/Hide Sidebar") {
                    NotificationCenter.default.post(name: .toggleSidebar, object: nil)
                }
                .keyboardShortcut("b", modifiers: .command)
                Button("Open Tab Beside") {
                    NotificationCenter.default.post(name: .splitActiveTab, object: nil)
                }
                .keyboardShortcut("\\", modifiers: .command)
            }
            // Take over ⌘W: close the active tab, not the window
            CommandGroup(replacing: .saveItem) {
                Button("Close Tab") {
                    if let id = tabs.activeTabID { tabs.close(id) }
                }
                .keyboardShortcut("w", modifiers: .command)
                .disabled(tabs.activeTabID == nil)
                Button("Close Window") { NSApp.keyWindow?.performClose(nil) }
                    .keyboardShortcut("w", modifiers: [.command, .shift])
            }
            CommandGroup(after: .toolbar) {
                Button("Bigger Text") { TerminalManager.shared.changeFontSize(by: 1) }
                    .keyboardShortcut("+", modifiers: .command)
                Button("Smaller Text") { TerminalManager.shared.changeFontSize(by: -1) }
                    .keyboardShortcut("-", modifiers: .command)
                Button("Actual Size") { TerminalManager.shared.resetFontSize() }
                    .keyboardShortcut("0", modifiers: .command)
                Divider()
                Picker("Appearance", selection: $appearance) {
                    Text("System").tag(AppAppearance.system.rawValue)
                    Text("Light").tag(AppAppearance.light.rawValue)
                    Text("Dark").tag(AppAppearance.dark.rawValue)
                }
                .onChange(of: appearance) { _, value in AppAppearance.apply(value) }
                Toggle("Copy on Select", isOn: $copyOnSelect)
                Toggle("Reopen Tabs at Launch", isOn: $reopenTabs)
                Toggle("Metal Renderer", isOn: $useMetal)
                    .onChange(of: useMetal) { _, value in
                        TerminalManager.shared.setMetalRenderer(value)
                    }
                Button("Ignored Folders…") { IgnoredFolders.prompt() }
                Picker("Sidebar Order", selection: $sidebarOrder) {
                    Text("Fixed (folders A–Z, sessions by start)").tag(SidebarOrder.fixed.rawValue)
                    Text("Recent Activity First").tag(SidebarOrder.recent.rawValue)
                }
                Picker("Dark Terminal Colors", selection: $darkScheme) {
                    ForEach(DarkTerminalScheme.allCases) { scheme in
                        Text(scheme.name).tag(scheme.rawValue)
                    }
                }
                .onChange(of: darkScheme) { _, value in
                    TerminalManager.shared.setDarkScheme(DarkTerminalScheme(rawValue: value) ?? .vsCode)
                }
                Picker("Light Terminal Colors", selection: $lightScheme) {
                    ForEach(LightTerminalScheme.allCases) { scheme in
                        Text(scheme.name).tag(scheme.rawValue)
                    }
                }
                .onChange(of: lightScheme) { _, value in
                    TerminalManager.shared.setLightScheme(LightTerminalScheme(rawValue: value) ?? .white)
                }
                Divider()
            }
            CommandMenu("Claude") {
                Button("Voice Input") {
                    NotificationCenter.default.post(name: .showVoiceInput, object: nil)
                }
                .keyboardShortcut("m", modifiers: [.command, .control])
                Picker("Live text", selection: $voiceLiveProvider) {
                    ForEach(VoiceLiveProvider.allCases) { provider in
                        Text(provider.title).tag(provider.rawValue)
                    }
                }
                Picker("Transcribe model", selection: $voiceFinalProvider) {
                    ForEach(VoiceFinalTranscribeProvider.allCases) { provider in
                        Text(provider.title).tag(provider.rawValue)
                    }
                }
                Picker("Polish transcribe", selection: $voiceLocalPolishModel) {
                    ForEach(VoiceLocalPolishProvider.allCases) { provider in
                        Text(provider.title).tag(provider.rawValue)
                    }
                }
                .disabled(voiceFinalProvider == VoiceFinalTranscribeProvider.none.rawValue)
                Button("Toggle Terminal") {
                    NotificationCenter.default.post(name: .toggleTerminalPanel, object: nil)
                }
                .keyboardShortcut("`", modifiers: .control)
                Divider()
                Button("Refresh Provider Quotas") { QuotaCommandStore.shared.refresh() }
                Picker("Quota Refresh Interval", selection: $quotaRefreshInterval) {
                    ForEach(QuotaCommandStore.refreshIntervals, id: \.self) { minutes in
                        Text("\(minutes) minute\(minutes == 1 ? "" : "s")").tag(minutes)
                    }
                }
                .onChange(of: quotaRefreshInterval) { _, minutes in
                    QuotaCommandStore.shared.configurePolling(minutes: minutes)
                }
                Button("Quota Commands…") { QuotaCommandStore.prompt() }
                Button("Account & Status") { ClaudeCommands.send("/status", tabs: tabs) }
                    .disabled(!ClaudeCommands.canSend(tabs))
                Divider()

                Picker("Launch With", selection: Binding(
                    get: { _ = launchProfilesText; _ = defaultLaunchProfile
                           return LaunchProfiles.defaultProfile?.name ?? "" },
                    set: { defaultLaunchProfile = $0 }
                )) {
                    ForEach(LaunchProfiles.all) { profile in
                        Text(profile.name).tag(profile.name)
                    }
                }
                Button("Edit Launch Commands…") { LaunchProfiles.prompt() }
                Toggle("Accept Input from Other Apps (lark-bridge)", isOn: $controlSocket)
                    .onChange(of: controlSocket) { _, _ in ControlServer.shared.update() }

                Divider()

                Button("Switch Account…") {
                    ClaudeCommands.logIn(as: nil, accounts: accounts, tabs: tabs)
                }
                .keyboardShortcut("l", modifiers: [.command, .shift])

                AccountItems(accounts: accounts, tabs: tabs, usage: usage)
            }
            CommandMenu("Tabs") {
                Button("Quick Switch…") {
                    NotificationCenter.default.post(name: .showQuickSwitcher, object: nil)
                }
                .keyboardShortcut("p", modifiers: .command)
                Button("Previous Tab") { tabs.activateAdjacent(-1) }
                    .keyboardShortcut(.leftArrow, modifiers: .command)
                    .disabled(tabs.tabs.count < 2)
                Button("Next Tab") { tabs.activateAdjacent(1) }
                    .keyboardShortcut(.rightArrow, modifiers: .command)
                    .disabled(tabs.tabs.count < 2)
                Button("Previous Tab (iTerm)") { tabs.activateAdjacent(-1) }
                    .keyboardShortcut("[", modifiers: [.command, .shift])
                    .disabled(tabs.tabs.count < 2)
                Button("Next Tab (iTerm)") { tabs.activateAdjacent(1) }
                    .keyboardShortcut("]", modifiers: [.command, .shift])
                    .disabled(tabs.tabs.count < 2)
                Divider()
                ForEach(1..<10, id: \.self) { number in
                    Button("Tab \(number)") { tabs.activate(index: number - 1) }
                        .keyboardShortcut(KeyEquivalent(Character("\(number)")), modifiers: .command)
                        .disabled(tabs.tabs.count < number)
                }
            }
        }
    }
}

/// The File menu. A view (rather than inline buttons) so it can reach
/// `openWindow` for "New Window", which `.newItem` no longer provides.
///
/// Plain references, not @ObservedObject: these commands only call methods,
/// they show no state, so there is nothing to observe.
private struct NewItemCommands: View {
    let store: SessionStore
    let tabs: TabsModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("New Claude Session") {
            tabs.openNewSession()
            store.refreshSoon()
        }
        .keyboardShortcut("n", modifiers: .command)

        Button("New Claude Session in Folder…") {
            NotificationCenter.default.post(name: .newClaudeSessionInFolder, object: nil)
        }
        .keyboardShortcut("n", modifiers: [.command, .shift])

        Button("New Terminal Tab") { tabs.openNewTab() }
            .keyboardShortcut("t", modifiers: .command)

        Divider()

        Button("New Window") { openWindow(id: "main") }
            .keyboardShortcut("n", modifiers: [.command, .option])

        Button("Refresh Sessions") { store.refresh() }
            .keyboardShortcut("r", modifiers: .command)
    }
}

/// View → Appearance: follow macOS, or pin the app (and its terminals) to
/// light or dark. Terminals re-theme through TerminalManager's
/// effectiveAppearance observer.
enum AppAppearance: String {
    case system, light, dark
    static let key = "appAppearance"

    static func apply(_ raw: String) {
        let appearance: NSAppearance? = switch AppAppearance(rawValue: raw) ?? .system {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
        if let app = NSApp {
            app.appearance = appearance
        } else {
            DispatchQueue.main.async { NSApp.appearance = appearance }
        }
    }
}

/// ClaudeHub → Restart: quit, then open the same app again once it has gone.
///
/// Quitting goes through the usual path, so the "terminals are still running"
/// question still gets asked; answering Cancel leaves the app running and the
/// helper simply finds it never exited.
enum AppRestart {
    static func restart() {
        let pid = ProcessInfo.processInfo.processIdentifier
        let app = Bundle.main.bundlePath
        // Waits up to 60s for this process to exit, then reopens the bundle.
        let script = """
        for i in $(seq 1 300); do kill -0 \(pid) 2>/dev/null || { open "$0"; exit 0; }; sleep 0.2; done
        """
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = ["-c", script, app]
        do { try helper.run() } catch { return }
        NSApp.terminate(nil)
        // Still here: the quit was cancelled, so there is nothing to reopen.
        helper.terminate()
    }
}
