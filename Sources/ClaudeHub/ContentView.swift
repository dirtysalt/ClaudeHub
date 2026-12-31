import SwiftUI

struct ContentView: View {
    @EnvironmentObject var store: SessionStore
    @EnvironmentObject var tabs: TabsModel
    @EnvironmentObject var accounts: AccountStore
    @EnvironmentObject var usage: UsageStore
    @EnvironmentObject var git: GitStore
    /// Which agent each conversation is currently on (see AgentLinks).
    @ObservedObject var agentLinks = AgentLinks.shared
    @State private var agentSwitchError: String?
    @State private var isSwitchingAgent = false
    @ObservedObject var terminalManager = TerminalManager.shared
    @ObservedObject var updates = UpdateChecker.shared
    @Environment(\.colorScheme) private var colorScheme
    /// One chat, normally — the one in front of you. ⌘- and ⇧-click gather
    /// more, to delete together.
    @State private var selectedSessionIDs: Set<String> = []
    @State private var searchText = ""
    @State private var showMCPManager = false
    @State private var showQuickSwitcher = false
    @State private var showHiddenSessions = false
    @State private var terminalPanelVisible = false
    @State private var terminalPanelTabs: [String: TerminalTab] = [:]
    @State private var terminalPanelTab: TerminalTab?
    /// Watched only so the list redraws when View → Ignored Folders… saves;
    /// the filter itself asks `SessionStore.isHidden`.
    @AppStorage(IgnoredFolders.key) private var ignoredFolders = IgnoredFolders.defaultsText
    /// Watched so the "… With" menus follow Claude → Edit Launch Commands….
    @AppStorage(LaunchProfiles.key) private var launchProfilesText = ""
    @AppStorage(LaunchProfiles.defaultKey) private var defaultLaunchProfile = ""
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var pendingDeletion: [ClaudeSession] = []
    @State private var deletionScope = ""
    @State private var deleteError: String?
    @State private var iTermError: String?
    /// A session still running in another terminal (tmux, iTerm2) that was
    /// clicked in the sidebar; the confirmation to stop it and resume it here.
    @State private var pendingTakeover: Takeover?
    @State private var takeoverError: String?
    @ObservedObject private var voice = VoiceCoordinator.shared.model
    /// The chat whose name is being edited in the title bar, if any.
    @State private var renamingSessionID: String?
    @State private var renameDraft = ""
    @State private var renameError: String?
    @FocusState private var renameFieldFocused: Bool

    /// Matches the SwiftTerm palette background in TerminalManager.
    private var terminalBackground: SwiftUI.Color {
        // Read through `generation`, which a scheme change bumps, so the pane
        // behind the terminal repaints along with it.
        _ = terminalManager.generation
        return Color(nsColor: colorScheme == .dark
                     ? DarkTerminalScheme.current.background
                     : LightTerminalScheme.current.background)
    }

    @AppStorage(SidebarOrder.key) private var sidebarOrder = SidebarOrder.fixed.rawValue
    /// The sidebar's Changes section, folded unless you open it.

    /// Sessions the sidebar leaves out right now — hidden by hand or by an
    /// ignored folder — for the eye button.
    private var hiddenSessionCount: Int {
        store.projects.reduce(0) { count, project in
            count + project.sessions.filter(store.isHidden).count
        }
    }

    private var filteredProjects: [ClaudeProject] {
        let fixed = SidebarOrder(rawValue: sidebarOrder) != .recent
        // The store hands projects and sessions over newest activity first.
        // Fixed order keeps rows where they are while sessions work and the
        // sidebar refreshes: folders by path, sessions by when they started.
        let projects = fixed
            ? store.projects.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
            : store.projects
        let visible: [ClaudeProject] = projects.compactMap { project in
            var copy = project
            let sessions = project.sessions.filter {
                showHiddenSessions || !store.isHidden($0)
            }
            copy.sessions = store.ordered(fixed
                ? sessions.sorted { ($0.startedAt ?? $0.lastActivity) > ($1.startedAt ?? $1.lastActivity) }
                : sessions)
            return copy.sessions.isEmpty ? nil : copy
        }
        .appendingWorktrees(git.worktreesByRoot)
        guard !searchText.isEmpty else { return visible }
        let query = searchText.lowercased()
        return visible.compactMap { project in
            if project.name.lowercased().contains(query) { return project }
            let sessions = project.sessions.filter { $0.title.lowercased().contains(query) }
            guard !sessions.isEmpty else { return nil }
            var copy = project
            copy.sessions = sessions
            return copy
        }
    }

    /// A session's dot comes from the tab running it — which may be the tab it
    /// was started in (⌘N) or one opened under another account, so the tab id
    /// is not always the session id.
    private func activity(of session: ClaudeSession) -> TerminalActivity {
        let id = agentLinks.conversation(forClaude: session.id)?.currentID ?? session.id
        guard let tab = tabs.tab(forSessionID: id) else { return .stopped }
        return terminalManager.activity(of: tab.id)
    }

    /// Where the conversation of the tab in front of you is written down.
    private var activeTranscript: URL? {
        guard let sessionID = tabs.activeTab?.sessionID else { return nil }
        return session(withID: sessionID)?.transcriptURL
    }

    private func step(forward: Bool) {
        guard let id = tabs.activeTabID, !findTerm.isEmpty else { return }
        findShown = true

        // A conversation is searched in its transcript, so stepping walks the
        // results rather than the handful of screens the terminal still holds.
        guard findResults.isEmpty else {
            let next = (findSelected ?? (forward ? -1 : 0)) + (forward ? 1 : -1)
            findSelected = min(max(next, 0), findResults.count - 1)
            return
        }
        findMatches = terminalManager.find(findTerm, in: id, forward: forward)
    }

    private func searchFromStart() {
        guard let id = tabs.activeTabID else { return }
        guard !findTerm.isEmpty else {
            terminalManager.clearFind(in: id)
            findMatches = (0, 0)
            findResults = []
            findSelected = nil
            return
        }
        guard let transcript = activeTranscript else {
            findResults = []
            findMatches = terminalManager.findFromStart(findTerm, in: id)
            return
        }
        let term = findTerm
        // A short pause after the last keystroke: searching on every
        // character rebuilt the result list four times to type "they".
        findWork?.cancel()
        // Cancelling the work item only stops a search that has not started;
        // the token stops one already reading the file.
        findToken.cancelled = true
        let token = SearchToken()
        findToken = token
        let work = DispatchWorkItem {
            let found = TranscriptSearch.search(term, in: transcript,
                                                isCancelled: { token.cancelled })
            guard !token.cancelled else { return }
            DispatchQueue.main.async {
                // The field may have moved on while the file was being read.
                guard term == findTerm else { return }
                findResults = found
                findSelected = found.isEmpty ? nil : 0
                findMatches = (found.isEmpty ? 0 : 1, found.count)
            }
        }
        findWork = work
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    private func closeFind() {
        if let id = tabs.activeTabID { terminalManager.clearFind(in: id) }
        findShown = false
        findTerm = ""
        findMatches = (0, 0)
        findResults = []
        findSelected = nil
        jumpNote = nil
    }

    /// Scrolls the terminal to a transcript result, when it is still in the
    /// scrollback. Claude Code only redraws the recent tail of a conversation
    /// on resume, so an older message has nowhere to jump to — the result row
    /// shows the whole message instead and says so.
    private func jump(toResult index: Int?) {
        jumpNote = nil
        guard let index, findResults.indices.contains(index),
              let id = tabs.activeTabID else { return }
        // The transcript holds markdown; the terminal shows it rendered — no
        // asterisks, bullets redrawn, so the snippet is taken from a plain
        // version of the line, and tried at three lengths: long enough to be
        // unique first, short enough to survive a wrapped row last.
        let line = Self.plainText(findResults[index].line)
        let start = line.range(of: findTerm, options: .caseInsensitive)?.lowerBound ?? line.startIndex
        let rest = String(line[start...])
        for length in [40, 22, 12] {
            let snippet = String(rest.prefix(length)).trimmingCharacters(in: .whitespaces)
            guard snippet.count >= min(length, findTerm.count) else { continue }
            if terminalManager.findFromStart(snippet, in: id).total > 0 { return }
        }
        // Fullscreen Claude Code draws on the alternate screen, which has no
        // scrollback: only what is on screen exists in the terminal at all.
        jumpNote = terminalManager.isOnAlternateScreen(id)
            ? "Not on screen right now (fullscreen Claude Code keeps only the visible part in the terminal) — shown here instead"
            : "Older than the terminal's scrollback — shown here instead"
    }

    /// A transcript line with its markdown taken off, the way Claude Code
    /// draws it.
    private static func plainText(_ text: String) -> String {
        var plain = text
        for token in ["**", "__", "`", "~~"] {
            plain = plain.replacingOccurrences(of: token, with: "")
        }
        plain = plain.replacingOccurrences(of: #"^\s*(?:[-*•>]|\d+\.|#+)\s+"#, with: "",
                                           options: .regularExpression)
        return plain.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    /// The limits of the account the tab you are looking at is running as.
    ///
    /// Not the active account: a session keeps the account it started with, so
    /// after switching you can be reading a tab on one account while new
    /// sessions would start on another. Showing the second account's bars over
    /// the first account's conversation is how a session that has run out sits
    /// under a bar reading 1%.
    private var usageReadout: UsageReadout {
        if let account = tabs.activeTab.flatMap({ terminalManager.profile(of: $0) }) {
            let status = accounts.status(of: account)
            return UsageReadout(session: status.session,
                                week: status.week,
                                account: account,
                                problem: status.problem ?? status.unverified,
                                isBusy: status.isChecking,
                                updated: status.limitsAt)
        }
        return UsageReadout(session: usage.signedInSession,
                            week: usage.signedInWeek,
                            account: accounts.current?.email ?? "the signed-in account",
                            problem: usage.signedInError,
                            isBusy: usage.isProbing,
                            updated: usage.signedInAt)
    }

    /// What is on screen, and therefore what counts as read. Only while the
    /// app is in front: a session that finished behind another window is
    /// precisely the one you need told about.
    private func syncVisibleTabs() {
        let visible = Set(tabs.visiblePanes)
        terminalManager.visibleTabs = visible
        if NSApplication.shared.isActive { terminalManager.markRead(visible) }
    }

    private func session(withID id: String) -> ClaudeSession? {
        for project in store.projects {
            if let session = project.sessions.first(where: { $0.id == id }) {
                return session
            }
        }
        return nil
    }

    var body: some View {
        // Split in two on purpose: one chain carrying every observer defeats
        // the type-checker, and the error it gives says nothing about why.
        window
        .onReceive(NotificationCenter.default.publisher(for: .toggleTerminalPanel)) { _ in
            toggleTerminalPanel()
        }
        .modifier(VoiceStateModifier(voice: voice, shortcut: { voiceShortcut() }))
        .onChange(of: tabs.currentFolder) { _, cwd in
            if terminalPanelVisible { selectTerminalPanel(for: cwd) }
        }
        .onChange(of: terminalManager.generation) { _, _ in
            closeExitedTerminalPanels()
        }
        .onReceive(NotificationCenter.default.publisher(for: .toggleSidebar)) { _ in
            withAnimation(.easeOut(duration: 0.2)) {
                columnVisibility = columnVisibility == .detailOnly ? .all : .detailOnly
            }
        }
        .confirmationDialog(deleteTitle, isPresented: deleteConfirmationBinding, titleVisibility: .visible) {
            Button("Move to Trash", role: .destructive) { confirmDeletion() }
                .keyboardShortcut(.defaultAction)
            Button("Cancel", role: .cancel) { pendingDeletion = [] }
        } message: {
            Text(deleteMessage)
        }
        .alert("Could not delete", isPresented: Binding(
            get: { deleteError != nil },
            set: { if !$0 { deleteError = nil } }
        )) {
            Button("OK", role: .cancel) { deleteError = nil }
        } message: {
            Text(deleteError ?? "")
        }
        .alert("Could not open in iTerm2", isPresented: Binding(
            get: { iTermError != nil },
            set: { if !$0 { iTermError = nil } }
        )) {
            Button("OK", role: .cancel) { iTermError = nil }
        } message: {
            Text(iTermError ?? "")
        }
        .alert("Could not rename", isPresented: Binding(
            get: { renameError != nil },
            set: { if !$0 { renameError = nil } }
        )) {
            Button("OK", role: .cancel) { renameError = nil }
        } message: {
            Text(renameError ?? "")
        }
        .alert("Could not switch agent", isPresented: Binding(
            get: { agentSwitchError != nil },
            set: { if !$0 { agentSwitchError = nil } }
        )) {
            Button("OK", role: .cancel) { agentSwitchError = nil }
        } message: {
            Text(agentSwitchError ?? "")
        }
        .alert("Session is running elsewhere", isPresented: Binding(
            get: { pendingTakeover != nil },
            set: { if !$0 { pendingTakeover = nil } }
        )) {
            Button("Stop and Resume Here") { confirmTakeover() }
            Button("Cancel", role: .cancel) {
                pendingTakeover = nil
                selectedSessionIDs = tabs.activeTab?.sessionID.map { [$0] } ?? []
            }
        } message: {
            if let request = pendingTakeover {
                let pids = request.occupants.map { String($0.pid) }.joined(separator: ", ")
                Text("“\(request.session.title)” is running in another terminal (pid \(pids)). Stop it and resume it here?")
            }
        }
        .alert("Could not stop that session", isPresented: Binding(
            get: { takeoverError != nil },
            set: { if !$0 { takeoverError = nil } }
        )) {
            Button("OK", role: .cancel) { takeoverError = nil }
        } message: {
            Text(takeoverError ?? "")
        }
    }

    private var window: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            sidebar
        } detail: {
            detail
                .toolbar { detailToolbar }
        }
        .onAppear {
            ControlServer.shared.update(tabs: tabs)
            store.refresh()
            accounts.refresh()
            // Loads the saved tokens (one keychain panel at most, off the main
            // thread) and checks each one: a token revoked since it was saved
            // should be visible on the chip, not on your first message.
            accounts.primeTokens()
            // Every saved account's limits, not just the active one: the menu
            // is where you decide which account to go to next.
            accounts.startLimitPolling()
            QuotaCommandStore.shared.startPolling()
            git.startPolling()
            voice.warmUp()
            let tabsModel = tabs
            let manager = terminalManager
            VoiceCoordinator.shared.localInsert = { text in
                guard let id = tabsModel.activeTabID else { return }
                manager.insertText(text, into: id, submit: false)
            }
            VoiceCoordinator.shared.localReplace = { old, new in
                guard let id = tabsModel.activeTabID,
                      manager.replaceInsertedText(old, with: new, in: id) else {
                    // Multi-line text or a closed tab: leave the final result
                    // on the clipboard rather than losing it.
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(new, forType: .string)
                    return
                }
            }
            syncVisibleTabs()
            updates.check()
        }

        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            store.refresh()
            // Coming back to the window is when what is on screen counts as seen.
            syncVisibleTabs()
            git.scan()
            // Coming back from the login page in the browser lands here.
            accounts.refresh()
        }
        .onChange(of: store.projects) { _, projects in
            // A ⌘N tab is titled after its folder until the transcript exists.
            tabs.adoptSessionTitles(from: projects)
            git.track(projects: projects.map(\.path))
        }
        .onChange(of: selectedSessionIDs) { _, ids in
            // Gathering several chats is picking what to act on, not asking to
            // open each one on the way.
            guard ids.count == 1, let id = ids.first, let session = session(withID: id) else { return }
            openInHub(session)
        }
        .onChange(of: tabs.activeTabID) { previous, _ in
            // Keep the sidebar in sync with the active tab (nil for fresh-session
            // tabs) — but never from inside the update that brought us here.
            //
            // Clicking a row is a round trip: the list writes the selection, that
            // opens the session, and the tab arriving lands right back here.
            // Writing the selection again at that point re-enters the update
            // SwiftUI is still applying, and the sidebar's table ends up walking
            // rows it has already let go of. Both crashes it takes the app down
            // with name that pass — `withSelectionUpdateGuard`, and an exception
            // thrown mid-layout — so the write waits for the next turn of the
            // loop, and only happens if it would change anything at all.
            let wanted: Set<String> = tabs.activeTab?.sessionID.map { [$0] } ?? []
            if wanted != selectedSessionIDs {
                DispatchQueue.main.async { selectedSessionIDs = wanted }
            }
            syncVisibleTabs()
            // A search belongs to the terminal it was run in.
            if let previous { terminalManager.clearFind(in: previous) }
            findMatches = (0, 0)
        }
        .onChange(of: tabs.panes) { _, panes in
            syncVisibleTabs()
            // A new pane arriving or leaving invalidates the old proportions.
            if paneFractions.count != panes.count { paneFractions = [] }
        }
        .onReceive(NotificationCenter.default.publisher(for: .newClaudeSessionInFolder)) { _ in
            newSessionInChosenFolder()
        }
        .onReceive(NotificationCenter.default.publisher(for: .deleteSelectedSession)) { _ in
            requestDeletionOfSelection()
        }
        .onReceive(NotificationCenter.default.publisher(for: .showMCPManager)) { _ in
            showMCPManager = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .showQuickSwitcher)) { _ in
            showQuickSwitcher = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .findInTab)) { _ in
            findShown = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .focusTab)) { note in
            guard let id = note.object as? String else { return }
            tabs.show(id)
        }
        .onReceive(NotificationCenter.default.publisher(for: .findNextMatch)) { _ in
            step(forward: true)
        }
        .onReceive(NotificationCenter.default.publisher(for: .findPreviousMatch)) { _ in
            step(forward: false)
        }
        .onReceive(NotificationCenter.default.publisher(for: .splitActiveTab)) { _ in
            // ⌘\ puts the next tab along beside this one, which is what you
            // want it for: a session and the terminal you are running against
            // it, side by side.
            guard let next = tabs.tabs.first(where: { !tabs.panes.contains($0.id) }) else { return }
            tabs.splitOff(next.id)
        }
        .onReceive(NotificationCenter.default.publisher(for: .activeAccountChanged)) { _ in
            // Switching account switches the whole window, not just what you
            // open next: every conversation restarts on the new account and
            // resumes where it was.
            terminalManager.restartConversations(tabs.tabs)
            usage.accountChanged()
        }
    }

    /// The projects as a directory tree, flattened in drawing order.
    private var sidebarRows: [SidebarRow] {
        SidebarTree.rows(for: filteredProjects) { path in
            searchText.isEmpty && store.collapsedProjects.contains(path)
        }
    }

    private func toggleFold(_ path: String) {
        withAnimation(.easeOut(duration: 0.18)) {
            store.setCollapsed(path, !store.collapsedProjects.contains(path))
        }
    }

    @ViewBuilder
    private func sidebarRow(_ row: SidebarRow) -> some View {
        switch row.kind {
        case .folder(let path, let label, let sessions):
            FolderRow(label: label,
                      path: path,
                      count: sessions.count,
                      isExpanded: !store.collapsedProjects.contains(path),
                      toggle: { toggleFold(path) })
                .selectionDisabled()
                .contextMenu { folderMenu(path: path, label: label, sessions: sessions) }
        case .project(let project, let label, let sessions):
            ProjectHeader(
                project: project,
                isExpanded: !store.collapsedProjects.contains(project.path),
                toggle: { toggleFold(project.path) },
                repos: git.repos(forProjectAt: project.path),
                newSession: { tabs.openNewSession(cwd: project.path); store.refreshSoon() },
                title: label,
                count: sessions.count,
                menu: { projectMenu(project, subtree: sessions) }
            )
            .selectionDisabled()
        case .session(let session):
            SessionRow(session: session,
                       agent: agentLinks.currentAgent(forClaude: session.id),
                       activity: activity(of: session),
                       isHidden: store.hiddenSessionIDs.contains(session.id),
                       isPinned: store.pinnedSessionIDs.contains(session.id))
                .clickable()
                .tag(session.id)
                .contextMenu {
                    // Right-clicking one of several selected chats is about
                    // all of them, the way it is in Finder.
                    if selectedSessionIDs.count > 1 && selectedSessionIDs.contains(session.id) {
                        selectionMenu()
                    } else {
                        sessionMenu(session)
                    }
                }
        }
    }

    @ViewBuilder
    private func folderMenu(path: String, label: String, sessions: [ClaudeSession]) -> some View {
        Button("New Terminal Tab in This Folder") { tabs.openNewTab(cwd: path) }
        Button("New iTerm2 Tab in This Folder") { tabs.openNewTab(cwd: path) }
        Divider()
        Button("Reveal in Finder") {
            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path)
        }
        if ITerm2.isInstalled {
            Button("Open in iTerm2") { openInITerm2(path) }
        }
        Button("Open in Terminal.app") { openInTerminalApp(path) }
        Button("Copy Path") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(path, forType: .string)
        }
        Divider()
        Button("Collapse All") { setAllCollapsed(true) }
        Button("Expand All") { setAllCollapsed(false) }
        Divider()
        Button("Delete All \(sessions.count) Sessions under \(label)…", role: .destructive) {
            requestDeletion(sessions, scope: "all \(sessions.count) sessions under \(label)")
        }
    }

    private var sidebar: some View {
        // Every row is a leaf, headers included: no Section, no DisclosureGroup.
        // Those make the sidebar an outline, and SwiftUI's outline has crashed
        // the app when a group changed shape while it was being redrawn — a
        // folded project is a section with no rows left.
        List(selection: $selectedSessionIDs) {
            // Folding is ours, not the system's: the sidebar's own
            // hover-to-fold toggle sat under the ⊕ and could leave a project
            // folded with no visible way back. A search shows every match
            // whatever is folded.
            ForEach(sidebarRows) { row in
                sidebarRow(row)
                    .padding(.leading, CGFloat(row.depth) * 14)
            }

        }
        .listStyle(.sidebar)
        .onDeleteCommand { requestDeletionOfSelection() }
        .searchable(text: $searchText, placement: .sidebar, prompt: "Search sessions")
        .navigationSplitViewColumnWidth(min: 240, ideal: 300, max: 420)
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 0) {
                HStack {
                    AccountChip(accounts: accounts, tabs: tabs, usage: usage)
                Spacer()
                Text("\(store.projects.map(\.sessions.count).reduce(0, +)) sessions")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("\(store.projects.count) projects · ClaudeHub v\(UpdateChecker.currentVersion)")
                if store.isLoading { ProgressView().controlSize(.small) }
                if updates.updateAvailable, let version = updates.latestVersion {
                    Button {
                        updates.downloadAndInstall()
                    } label: {
                        if updates.isInstalling {
                            ProgressView().controlSize(.mini)
                        } else {
                            Label("v\(version)", systemImage: "arrow.down.circle.fill")
                                .font(.caption)
                        }
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(Color.accentColor)
                    .help(updates.errorMessage
                          ?? "Update to ClaudeHub \(version) — downloads, installs, and relaunches")
                }
                if hiddenSessionCount > 0 {
                    Button {
                        showHiddenSessions.toggle()
                    } label: {
                        Image(systemName: showHiddenSessions ? "eye" : "eye.slash")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .help(showHiddenSessions
                          ? "Hide the \(hiddenSessionCount) hidden sessions again"
                          : "Show \(hiddenSessionCount) hidden sessions")
                }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                QuotaSidebarView(store: QuotaCommandStore.shared)
            }
            .background(.bar)
        }
        .toolbar {
            ToolbarItem {
                Button {
                    store.refresh()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .help("Rescan ~/.claude/projects")
            }
        }
        .sheet(isPresented: $showMCPManager) {
            MCPManagerView()
                .environmentObject(store)
                .environmentObject(tabs)
        }
        .sheet(isPresented: $showQuickSwitcher) {
            QuickSwitcherView(
                tabs: tabs,
                sessions: store.projects.flatMap(\.sessions)
                    .filter { !store.isHidden($0) },
                onOpenSession: { openInHub($0) }
            ) { showQuickSwitcher = false }
        }
    }

    /// The panes, side by side, with a handle between them you can drag.
    ///
    /// Widths are kept as fractions rather than points, so the split holds its
    /// proportions when the window is resized instead of one pane swallowing
    /// every extra pixel.
    private var paneStack: some View {
        GeometryReader { geometry in
            let ids = tabs.visiblePanes
            let available = max(1, geometry.size.width
                                - Self.handleWidth * CGFloat(max(0, ids.count - 1)))
            let widths = paneWidths(count: ids.count, available: available)
            HStack(spacing: 0) {
                ForEach(Array(ids.enumerated()), id: \.element) { index, id in
                    if let paneTab = tabs.tab(withID: id) {
                        pane(paneTab, at: index)
                            .frame(width: widths[index])
                        if index < ids.count - 1 {
                            PaneDivider(
                                width: Self.handleWidth,
                                onChange: { resizePanes(at: index, by: $0, available: available) },
                                onEnd: { paneDragBaseline = nil }
                            )
                        }
                    }
                }
            }
            // The split target only exists while a drag is over it — an
            // always-visible strip is dead space the rest of the time.
            .overlay(alignment: .trailing) { splitDropStrip }
        }
    }

    private static let handleWidth: CGFloat = 6

    private func paneWidths(count: Int, available: CGFloat) -> [CGFloat] {
        paneShares(count).map { available * CGFloat($0) }
    }

    /// Always sums to one, whatever state the stored fractions are in.
    private func paneShares(_ count: Int) -> [Double] {
        let equal = Array(repeating: 1.0 / Double(max(count, 1)), count: count)
        guard paneFractions.count == count else { return equal }
        let total = paneFractions.reduce(0, +)
        guard total > 0 else { return equal }
        return paneFractions.map { $0 / total }
    }

    /// Drag translation is measured from where the drag began, so the widths at
    /// that moment are the ones to add it to — using the live ones would apply
    /// the same movement again on every update.
    private func resizePanes(at index: Int, by dx: CGFloat, available: CGFloat) {
        let count = tabs.visiblePanes.count
        let base = paneDragBaseline ?? paneShares(count)
        if paneDragBaseline == nil { paneDragBaseline = base }
        guard base.indices.contains(index + 1), available > 0 else { return }

        // A pane narrower than this is a column of broken lines, not a view.
        let minimum = min(0.2, 260 / Double(available))
        var delta = Double(dx) / Double(available)
        delta = max(delta, minimum - base[index])
        delta = min(delta, base[index + 1] - minimum)

        var next = base
        next[index] += delta
        next[index + 1] -= delta
        paneFractions = next
    }

    /// One terminal, with a header when it is sharing the window.
    @ViewBuilder
    private func pane(_ tab: TerminalTab, at index: Int) -> some View {
        let isFocused = tab.id == tabs.activeTabID
        VStack(spacing: 0) {
            if tabs.panes.count > 1 {
                HStack(spacing: 6) {
                    TabStrip(pane: index, accounts: accounts)
                    Spacer(minLength: 4)
                    Button { tabs.maximisePane(index) } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 8, weight: .bold))
                            .frame(width: 16, height: 14)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Give this tab the whole window again — the other tabs stay open and keep running")
                    Button { tabs.closePane(index) } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 8, weight: .bold))
                            .frame(width: 16, height: 14)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Close this pane — the tab stays open")
                }
                .opacity(isFocused ? 1 : 0.6)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(.bar)
                .contentShape(Rectangle())
                .clickable()
                .onTapGesture(count: 2) { tabs.maximisePane(index) }
                .onTapGesture { tabs.activeTabID = tab.id }
                // Dropping a tab on a pane's header puts it in that pane.
                .dropDestination(for: String.self) { ids, _ in
                    guard let id = ids.first else { return false }
                    tabs.show(id, inPane: index)
                    return true
                }
                Divider()
            }
            if case .diff(let root) = tab.kind {
                DiffView(root: root,
                         openInEditor: { file in
                             openInVSCode((root as NSString).appendingPathComponent(file))
                         },
                         close: { tabs.close(tab.id) })
            } else {
                TerminalHostView(tab: tab,
                                 generation: terminalManager.generation,
                                 isFocused: isFocused,
                                 isLive: { tabs.tab(withID: tab.id) != nil })
                    .background(terminalBackground)
                    .overlay(alignment: .bottomLeading) {
                        if isFocused {
                            VStack(alignment: .leading, spacing: 6) {
                                if voice.phase != .idle, !voice.deliversExternally {
                                    VoiceTranscriptPreview(model: voice)
                                }
                                VoiceMarker(model: voice,
                                            activate: { voiceMarkerTapped() },
                                            stop: { voice.stopAndTranscribe() })
                            }
                            .padding(.leading, 12)
                            .padding(.bottom, 12)
                        }
                    }
            }
        }
    }

    /// The edge you drag a tab to when you want it beside what is already
    /// there rather than instead of it.
    @State private var splitTargeted = false
    @State private var paneFractions: [Double] = []
    @State private var findTerm = ""
    @State private var findShown = false
    @State private var findMatches = (index: 0, total: 0)
    @State private var findResults: [TranscriptMatch] = []
    @State private var findSelected: Int?
    /// Why the selected result could not be jumped to, when it could not.
    @State private var jumpNote: String?
    @State private var findWork: DispatchWorkItem?
    @State private var findToken = SearchToken()
    @State private var paneDragBaseline: [Double]?

    private var splitDropStrip: some View {
        Rectangle()
            .fill(splitTargeted ? Color.accentColor.opacity(0.22) : Color.clear)
            .frame(width: 18)
            .overlay {
                if splitTargeted {
                    Image(systemName: "rectangle.split.2x1")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.accentColor)
                }
            }
            .contentShape(Rectangle())
            .animation(.easeOut(duration: 0.15), value: splitTargeted)
            .dropDestination(for: String.self) { ids, _ in
                guard let id = ids.first else { return false }
                tabs.splitOff(id)
                return true
            } isTargeted: { splitTargeted = $0 }
    }

    /// The active tab's conversation, once the sidebar knows it: what the
    /// graph button draws and what the pencil renames.
    private var activeChat: ClaudeSession? {
        tabs.activeTab?.sessionID.flatMap(session(withID:))
    }

    // MARK: - Renaming

    private func isRenaming(_ tab: TerminalTab) -> Bool {
        renamingSessionID != nil && tab.sessionID == renamingSessionID
    }

    /// The pencil, or while it is in use, the name itself in a field where
    /// the title stood. Return keeps the new name, Esc keeps the old one, and
    /// clicking elsewhere keeps what you typed, as Finder does. An empty name
    /// gives the chat back the one Claude gave it.
    @ViewBuilder
    private var renameControl: some View {
        if let tab = tabs.activeTab, isRenaming(tab) {
            TextField("Chat name", text: $renameDraft)
                .textFieldStyle(.roundedBorder)
                .font(.headline)
                .frame(width: 340)
                .focused($renameFieldFocused)
                .onSubmit(commitRename)
                .onExitCommand(perform: cancelRename)
                .onChange(of: renameFieldFocused) { _, focused in
                    if !focused { commitRename() }
                }
                .onAppear {
                    // A toolbar field is not in the window yet on the first pass.
                    DispatchQueue.main.async { renameFieldFocused = true }
                }
        } else {
            Button(action: startRename) {
                Image(systemName: "pencil")
            }
            // A chat started a moment ago has no transcript to write to yet.
            .disabled(activeChat == nil)
            .help("Rename this chat")
        }
    }

    private func startRename() {
        guard let session = activeChat else { return }
        renameDraft = session.title
        renamingSessionID = session.id
    }

    private func cancelRename() {
        renamingSessionID = nil
        focusActiveTerminal()
    }

    private func commitRename() {
        guard let id = renamingSessionID else { return }
        renamingSessionID = nil
        defer { focusActiveTerminal() }
        guard let session = session(withID: id) else { return }
        let name = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name != session.title else { return }
        do {
            try store.rename(session, to: name)
        } catch {
            renameError = "“\(session.title)” keeps its name. \(error.localizedDescription)"
        }
    }

    /// Back to typing in the chat, the way it was before the pencil.
    /// Opens a session in a ClaudeHub tab. If it is still running in another
    /// terminal (lark-bridge in tmux, say), asks first — two claude processes
    /// must not write the same transcript — and stops it before resuming.
    private func openInHub(_ session: ClaudeSession, profile: String? = nil,
                           signedIn: Bool = false, launch: String? = nil) {
        if profile == nil, !signedIn, launch == nil,
           tabs.tab(forSessionID: session.id) != nil {
            tabs.openSession(session)
            return
        }
        let ownShells = terminalManager.liveShellPIDs()
        let startedAt = Date()
        func elapsed() -> String { String(format: "%.2fs", Date().timeIntervalSince(startedAt)) }
        TerminalManager.switchLog("openInHub session=\(session.id.prefix(8)) title=\(session.title) profile=\(profile ?? "nil") launch=\(launch ?? "nil") signedIn=\(signedIn) existingTab=\(tabs.tab(forSessionID: session.id)?.id ?? "nil") existingProfile=\(tabs.tab(forSessionID: session.id)?.launchProfile ?? "nil") ownShells=\(ownShells.sorted())")
        // Looking for a running claude / tmux window runs subprocesses; keep
        // them off the main thread, where this is called from a view update.
        DispatchQueue.global(qos: .userInitiated).async {
            // Running in a tmux window (lark-bridge): end it first — two
            // claudes must not write the same transcript — then ClaudeHub
            // starts and owns the conversation like any other tab.
            let target = TmuxSessions.target(forSessionID: session.id)
            TerminalManager.switchLog("openInHub target=\(target?.windowID ?? "nil") elapsed=\(elapsed())")
            if let target {
                TmuxSessions.kill(target)
                TerminalManager.switchLog("openInHub tmux killed elapsed=\(elapsed())")
            }
            let remaining = LiveClaudeSession.occupants(of: session.id)
                .filter { !LiveClaudeSession.isDescendant($0.pid, of: ownShells) }
            TerminalManager.switchLog("openInHub occupants=\(remaining.map(\.pid)) tmux=\(target != nil) elapsed=\(elapsed())")
            if target != nil {
                // We already closed the tmux window, so take over without
                // asking again: stop anything still holding the session, then
                // resume here.
                guard !remaining.isEmpty else {
                    DispatchQueue.main.async { self.openTakeover(session, profile: profile, signedIn: signedIn, launch: launch) }
                    return
                }
                LiveClaudeSession.stop(remaining, timeout: 2) { stopped in
                    TerminalManager.switchLog("openInHub stopped=\(stopped) elapsed=\(elapsed())")
                    if stopped {
                        self.openTakeover(session, profile: profile, signedIn: signedIn, launch: launch)
                    } else {
                        self.takeoverError = "Claude is still running as pid \(remaining.map { String($0.pid) }.joined(separator: ", "))."
                    }
                }
                return
            }
            DispatchQueue.main.async {
                if remaining.isEmpty {
                    self.openTakeover(session, profile: profile, signedIn: signedIn, launch: launch)
                } else {
                    // Another terminal (iTerm, Terminal): nothing was killed,
                    // so ask right away rather than waiting for it to exit.
                    self.pendingTakeover = Takeover(session: session, occupants: remaining,
                                                    profile: profile, signedIn: signedIn, launch: launch)
                }
            }
        }
    }

    /// Opens the session after any outside process on it is gone. Main thread.
    private func openTakeover(_ session: ClaudeSession, profile: String?,
                              signedIn: Bool, launch: String?) {
        TerminalManager.switchLog("openInHub calling openSession session=\(session.id.prefix(8)) launch=\(launch ?? "nil")")
        tabs.openSession(session, profile: profile, signedIn: signedIn, launch: launch)
        if launch != nil {
            // The new process picks its model at launch; rescan soon so the
            // sidebar badge reflects it without waiting for the next transcript
            // write / window activation.
            store.refreshSoon(after: 0.8)
            store.refreshSoon(after: 2.5)
        }
    }

    private func confirmTakeover() {
        guard let request = pendingTakeover else { return }
        pendingTakeover = nil
        LiveClaudeSession.stop(request.occupants, timeout: 3) { stopped in
            if stopped {
                tabs.openSession(request.session, profile: request.profile,
                                 signedIn: request.signedIn, launch: request.launch)
            } else {
                let pids = request.occupants.map { String($0.pid) }.joined(separator: ", ")
                takeoverError = "Claude is still running as pid \(pids). Stop it in its terminal, then try again."
                selectedSessionIDs = tabs.activeTab?.sessionID.map { [$0] } ?? []
            }
        }
    }

    private func focusActiveTerminal() {
        guard let tab = tabs.activeTab else { return }
        let terminal = terminalManager.terminal(for: tab)
        DispatchQueue.main.async { terminal.window?.makeFirstResponder(terminal) }
    }

    /// The floating mark on the focused terminal: start listening.
    private func voiceMarkerTapped() {
        if voice.phase == .idle { VoiceCoordinator.shared.toggle() }
    }

    /// ⌃⌘M, the toolbar mic and the menu item: start/stop through the
    /// coordinator so the same hotkey works from other apps too.
    private func voiceShortcut() {
        VoiceCoordinator.shared.toggle()
    }

    private func toggleTerminalPanel() {
        if terminalPanelVisible {
            terminalPanelVisible = false
            focusActiveTerminal()
            return
        }
        selectTerminalPanel(for: tabs.currentFolder)
        terminalPanelVisible = true
    }

    private func selectTerminalPanel(for cwd: String) {
        if let existing = terminalPanelTabs[cwd] {
            terminalPanelTab = existing
            return
        }
        let tab = TerminalTab(
            id: "integrated-terminal-\(UUID().uuidString)",
            title: "Terminal",
            cwd: cwd,
            kind: .shell
        )
        terminalPanelTabs[cwd] = tab
        terminalPanelTab = tab
    }

    private func closeExitedTerminalPanels() {
        let exited = terminalPanelTabs.filter { terminalManager.isDead($0.value.id) }
        for (cwd, tab) in exited {
            terminalPanelTabs[cwd] = nil
            if terminalPanelTab?.id == tab.id {
                terminalPanelTab = nil
                terminalPanelVisible = false
            }
            terminalManager.closeTerminal(for: tab.id)
        }

        let exitedShellTabs = tabs.tabs.compactMap { tab -> String? in
            guard case .shell = tab.kind, terminalManager.isDead(tab.id) else { return nil }
            return tab.id
        }
        for id in exitedShellTabs {
            tabs.close(id)
        }
    }

    @ToolbarContentBuilder
    private var detailToolbar: some ToolbarContent {
        if tabs.activeTab?.isChat == true {
            ToolbarItem(placement: .navigation) { renameControl }
        }

        ToolbarItemGroup(placement: .primaryAction) {
            if Self.vsCodeURL != nil {
                Button {
                    openInVSCode(tabs.currentFolder)
                } label: {
                    Image(systemName: "chevron.left.forwardslash.chevron.right")
                }
                .help("Open \(TabsModel.folderName(tabs.currentFolder)) in VS Code")
            }

            Button {
                if let session = activeChat {
                    openGraph(session, alongside: true)
                }
            } label: {
                Image(systemName: "point.3.connected.trianglepath.dotted")
            }
            .disabled(activeChat == nil)
            .help("Watch this session as a flow graph, beside the conversation")

            Menu {
                Section("Open beside this one") {
                    ForEach(tabs.tabs.filter { !tabs.panes.contains($0.id) }) { tab in
                        Button(tab.title) { tabs.splitOff(tab.id) }
                    }
                }
                if tabs.groups.count > 1 {
                    Divider()
                    Button("Close Other Panes") { tabs.maximisePane(tabs.focusedPane) }
                }
            } label: {
                Image(systemName: "rectangle.split.2x1")
            }
            .disabled(tabs.tabs.count <= 1)
            .help("Show two or three tabs side by side (⌘\\) — or drag a tab to the right edge")

            Button {
                voiceShortcut()
            } label: {
                Image(systemName: voice.phase == .recording ? "mic.fill" : "mic")
                    .foregroundStyle(voice.phase == .recording ? Color.red : Color.primary)
            }
            .help("Voice input (⌃⌘M)")

            Menu {
                Section(TabsModel.folderName(tabs.currentFolder)) {
                    Button("New Claude Session") { newSession() }
                    Button("New Terminal Tab") { tabs.openNewTab() }
                    Button("New iTerm2 Tab") { tabs.openNewTab() }
                }
                Divider()
                Button("New Claude Session in Folder…") { newSessionInChosenFolder() }
                if !store.projects.isEmpty {
                    Section("Start in project") {
                        ForEach(store.projects.prefix(10)) { project in
                            Button(project.name) { newSession(in: project.path) }
                                .help(project.path)
                        }
                    }
                }
            } label: {
                Image(systemName: "plus")
            } primaryAction: {
                if tabs.activeTab == nil { newSessionInChosenFolder() } else { newSession() }
            }
            .help("New Claude session (⌘N) — hold for a terminal, another folder, or a project")
        }
    }

    @ViewBuilder
    private var detail: some View {
        if let tab = tabs.activeTab {
            VStack(spacing: 0) {
                // Split panes carry their own tab strips in their headers.
                if tabs.groups.count <= 1 {
                    TabBarView(accounts: accounts)
                    Divider()
                }
                if tab.isCommand, let link = terminalManager.signInURL(in: tab.id) {
                    SignInLinkBar(url: link)
                    Divider()
                }
                if findShown {
                    FindBar(term: $findTerm,
                            matches: findMatches,
                            results: findResults,
                            selected: $findSelected,
                            jumpNote: jumpNote,
                            searchesTranscript: activeTranscript != nil,
                            search: searchFromStart,
                            step: step,
                            close: closeFind)
                        // Clicking a result or stepping with ⌘G goes to it.
                        .onChange(of: findSelected) { _, index in jump(toResult: index) }
                    Divider()
                }
                paneStack
                if terminalPanelVisible, let panelTab = terminalPanelTab {
                    Divider()
                    HStack(spacing: 7) {
                        Image(systemName: "terminal")
                            .font(.system(size: 10, weight: .medium))
                        Text("Terminal")
                            .font(.caption.weight(.semibold))
                        Text(panelTab.cwd)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button {
                            terminalManager.relaunch(panelTab)
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 9, weight: .semibold))
                        }
                        .buttonStyle(.plain)
                        .help("Restart Terminal")
                        Button {
                            toggleTerminalPanel()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9, weight: .semibold))
                        }
                        .buttonStyle(.plain)
                        .help("Hide Terminal (⌃`)")
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 27)
                    .background(.bar)
                    TerminalHostView(tab: panelTab,
                                     generation: terminalManager.generation,
                                     isFocused: true)
                        .frame(height: 220)
                        .background(terminalBackground)
                }
            }
            .navigationTitle(tab.title)
            .navigationSubtitle(tab.cwd)
            .modifier(HidesTitle(hidden: isRenaming(tab)))
            // Going to another tab is clicking elsewhere too.
            .onChange(of: tab.id) { _, _ in commitRename() }
        } else {
            ContentUnavailableView {
                Label("ClaudeHub", systemImage: "terminal")
            } description: {
                Text("Pick a session in the sidebar to resume it right here,\nor start a fresh one.")
            } actions: {
                HStack {
                    Button("New Session…") { newSessionInChosenFolder() }
                        .buttonStyle(.borderedProminent)
                    if let recent = store.projects.first {
                        Button("New Session in \(recent.name)") { newSession(in: recent.path) }
                    }
                }
            }
        }
    }

    // MARK: - Starting sessions

    private func newSession(in folder: String? = nil, launch: String? = nil) {
        tabs.openNewSession(cwd: folder, launch: launch)
        store.refreshSoon()
    }

    /// The launch profiles, when there is a choice to make.
    private var launchChoices: [LaunchProfile] {
        _ = launchProfilesText; _ = defaultLaunchProfile
        let all = LaunchProfiles.all
        return all.count > 1 ? all : []
    }

    private func launchLabel(_ profile: LaunchProfile) -> String {
        profile.name == LaunchProfiles.defaultProfile?.name ? "\(profile.name) (default)" : profile.name
    }

    /// Hands the conversation to the other agent: its turns are translated
    /// into that agent's own transcript, then opened there.
    private func handOver(_ session: ClaudeSession, to agent: ChatAgent) {
        guard !isSwitchingAgent else { return }
        isSwitchingAgent = true
        // Two agents on one conversation would each write their own transcript
        // and drift apart: the tab that is running goes before the copy is
        // taken, so the transcript is settled.
        let conversation = agentLinks.conversation(forClaude: session.id)
        let ids = Set([session.id, conversation?.openCodeID].compactMap { $0 })
        for tab in tabs.tabs where tab.sessionID.map({ ids.contains($0) }) == true {
            tabs.close(tab.id)
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let result = AgentLinks.shared.handOver(claudeID: session.id, cwd: session.cwd,
                                                    title: session.title, to: agent)
            DispatchQueue.main.async {
                isSwitchingAgent = false
                switch result {
                case .success(let id):
                    if agent == .opencode {
                        tabs.openOpenCodeSession(id: id, title: session.title, cwd: session.cwd)
                    } else {
                        tabs.openSession(session)
                    }
                case .failure(let error):
                    tabs.openSession(session)
                    agentSwitchError = error.message
                }
            }
        }
    }

    /// ⇧⌘N — pick any folder on disk, no existing session needed.
    private func newSessionInChosenFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = "Choose the folder for the new Claude session"
        panel.prompt = "Start Session"
        panel.directoryURL = URL(fileURLWithPath: tabs.currentFolder)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        newSession(in: url.path)
    }

    // MARK: - Menus

    @ViewBuilder
    private func sessionMenu(_ session: ClaudeSession) -> some View {
        let current = agentLinks.currentAgent(forClaude: session.id)
        if current != .claude {
            Button("Continue in Claude") { handOver(session, to: .claude) }
                .disabled(isSwitchingAgent)
        }
        if current != .opencode {
            Button("Continue in OpenCode") { handOver(session, to: .opencode) }
                .disabled(isSwitchingAgent || OpenCodeTranscript.executable == nil)
        }
        Divider()
        if agentLinks.currentAgent(forClaude: session.id) == .claude,
           !accounts.tokenProfiles.isEmpty {
            Menu("Resume as") {
                ForEach(accounts.tokenProfiles, id: \.self) { profile in
                    Button(accounts.describe(profile: profile)) {
                        openInHub(session, profile: profile)
                    }
                }
                // Without this there is no way back to the CLI's own login
                // once a saved account is the active one.
                Button(accounts.current.map { "\($0.email) (signed in)" } ?? "Signed-in account") {
                    openInHub(session, signedIn: true)
                }
            }
            Divider()
        }
        if agentLinks.currentAgent(forClaude: session.id) == .claude,
           !launchChoices.isEmpty {
            Menu("Resume With") {
                ForEach(launchChoices) { profile in
                    Button(launchLabel(profile)) { openInHub(session, launch: profile.name) }
                }
            }
            Divider()
        }
        if store.pinnedSessionIDs.contains(session.id) {
            Button("Unpin Chat") { store.setPinned(session, false) }
        } else {
            Button("Pin Chat to Top") { store.setPinned(session, true) }
        }
        Divider()
        Button("Copy Session ID") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(session.id, forType: .string)
        }
        .help("Copy this ID to share the session with another agent")
        Button("New Session in This Folder") { newSession(in: session.cwd) }
        Button("New Terminal Tab in This Folder") { tabs.openNewTab(cwd: session.cwd) }
        Button("New iTerm2 Tab in This Folder") { tabs.openNewTab(cwd: session.cwd) }
        Divider()
        Button("Watch as Flow Graph") { openGraph(session, alongside: false) }
        Button("Watch Alongside") { openGraph(session, alongside: true) }
        Divider()
        if Self.vsCodeURL != nil {
            Button("Open in VS Code") { openInVSCode(session.cwd) }
        }
        if CursorEditor.applicationURL != nil {
            Button("Open in Cursor") { CursorEditor.open(session.cwd) }
        }
        if ITerm2.isInstalled {
            Button("Open in iTerm2") { openInITerm2(session.cwd) }
        }
        Button("Open in Terminal.app") { openInTerminalApp(session.cwd) }
        Button("Reveal Folder in Finder") {
            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: session.cwd)
        }
        Divider()
        if store.hiddenSessionIDs.contains(session.id) {
            Button("Unhide Session") { store.setHidden(session, false) }
        }
        Button("Delete Session…", role: .destructive) {
            requestDeletion([session], scope: "“\(session.title)”")
        }
    }

    @ViewBuilder
    private func selectionMenu() -> some View {
        let count = selectedSessions.count
        Button(count == 1 ? "Delete Session…" : "Delete \(count) Sessions…", role: .destructive) {
            requestDeletionOfSelection()
        }
    }

    private func setAllCollapsed(_ collapsed: Bool) {
        withAnimation(.easeOut(duration: 0.18)) {
            // Folders as well as projects: every directory the tree draws.
            let paths = SidebarTree.rows(for: filteredProjects) { _ in false }.compactMap { row -> String? in
                switch row.kind {
                case .folder(let path, _, _): return path
                case .project(let project, _, _): return project.path
                case .session: return nil
                }
            }
            for path in paths { store.setCollapsed(path, collapsed) }
        }
    }

    @ViewBuilder
    private func projectMenu(_ project: ClaudeProject, subtree: [ClaudeSession]) -> some View {
        Button("New Session in This Project") { newSession(in: project.path) }
        if !launchChoices.isEmpty {
            Menu("New Session With") {
                ForEach(launchChoices) { profile in
                    Button(launchLabel(profile)) { newSession(in: project.path, launch: profile.name) }
                }
            }
        }
        Button("New Terminal Tab in This Project") { tabs.openNewTab(cwd: project.path) }
        Button("New iTerm2 Tab in This Project") { tabs.openNewTab(cwd: project.path) }
        Divider()
        if Self.vsCodeURL != nil {
            Button("Open in VS Code") { openInVSCode(project.path) }
        }
        if CursorEditor.applicationURL != nil {
            Button("Open in Cursor") { CursorEditor.open(project.path) }
        }
        if ITerm2.isInstalled {
            Button("Open in iTerm2") { openInITerm2(project.path) }
        }
        Button("Open in Terminal.app") { openInTerminalApp(project.path) }
        Button("Reveal in Finder") {
            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: project.path)
        }
        Button("Copy Path") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(project.path, forType: .string)
        }
        Divider()
        Button("Collapse All") { setAllCollapsed(true) }
        Button("Expand All") { setAllCollapsed(false) }
        Divider()
        Button("Delete All Sessions in \(project.name)…", role: .destructive) {
            requestDeletion(project.sessions, scope: "all \(project.sessions.count) sessions in \(project.name)")
        }
        if subtree.count > project.sessions.count {
            Button("Delete All \(subtree.count) Sessions under \(project.name)…", role: .destructive) {
                requestDeletion(subtree, scope: "all \(subtree.count) sessions under \(project.name)")
            }
        }
    }

    // MARK: - Deleting

    private var deleteConfirmationBinding: Binding<Bool> {
        Binding(get: { !pendingDeletion.isEmpty }, set: { if !$0 { pendingDeletion = [] } })
    }

    private var deleteTitle: String {
        pendingDeletion.count == 1 ? "Delete this session?" : "Delete \(pendingDeletion.count) sessions?"
    }

    private var deleteMessage: String {
        // The tab may be running as another account, so find it by the chat it holds.
        let running = pendingDeletion.filter { session in
            tabs.tab(forSessionID: session.id).map { terminalManager.isRunning($0.id) } ?? false
        }.count
        var text = "Deleting \(deletionScope) moves "
            + (pendingDeletion.count == 1 ? "the transcript" : "their transcripts") + " to the Trash. "
            + "The chat disappears from ClaudeHub and can no longer be resumed."
        if running > 0 {
            text += running == 1
                ? "\n\nIts open tab will be closed and the running process ended."
                : "\n\n\(running) open tabs will be closed and their running processes ended."
        }
        return text
    }

    private func requestDeletion(_ sessions: [ClaudeSession], scope: String) {
        guard !sessions.isEmpty else { return }
        deletionScope = scope
        pendingDeletion = sessions
    }

    /// The chats a delete of the selection reaches, in sidebar order.
    private var selectedSessions: [ClaudeSession] {
        // One is the chat in front of you, whether its project is folded or not.
        if selectedSessionIDs.count == 1, let id = selectedSessionIDs.first {
            return session(withID: id).map { [$0] } ?? []
        }
        // Several are only the ones you can still see: a search or a fold
        // takes rows off screen without unselecting them, and a delete should
        // not reach chats you are no longer looking at.
        return sidebarRows.compactMap { row -> ClaudeSession? in
            if case .session(let session) = row.kind, selectedSessionIDs.contains(session.id) {
                return session
            }
            return nil
        }
    }

    /// The ⌫ key in the sidebar, ⌘⌫ from the menu, or the menu on a selection.
    private func requestDeletionOfSelection() {
        let sessions = selectedSessions
        guard let first = sessions.first else { return }
        requestDeletion(sessions, scope: sessions.count == 1 ? "“\(first.title)”" : "these \(sessions.count) sessions")
    }

    private func confirmDeletion() {
        let sessions = pendingDeletion
        pendingDeletion = []
        guard !sessions.isEmpty else { return }

        let ids = Set(sessions.map(\.id))
        tabs.closeTabs(forSessionIDs: ids)
        selectedSessionIDs.subtract(ids)

        let failed = store.delete(sessions)
        guard !failed.isEmpty else { return }
        deleteError = failed.count == 1
            ? "“\(failed[0].title)” could not be moved to the Trash. Check the file's permissions."
            : "\(failed.count) sessions could not be moved to the Trash. Check the files' permissions."
    }

    /// nil when VS Code is not installed, which hides the menu item.
    private static let vsCodeURL: URL? =
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.microsoft.VSCode")

    /// Opens the session as a zoetrope flow graph — in a fresh tab, or split
    /// into its own pane beside the conversation. A running session is
    /// followed at its live edge; a finished one replays from the start.
    private func openGraph(_ session: ClaudeSession, alongside: Bool) {
        let command: String
        if let zoe = TerminalManager.shared.zoePath {
            let running = tabs.tab(forSessionID: session.id)
                .map { terminalManager.isRunning($0.id) } ?? false
            command = "\(ClaudeSession.shellQuote(zoe)) \(ClaudeSession.shellQuote(session.fileURL.path))"
                + (running ? " --follow" : "")
        } else {
            command = """
                echo 'zoetrope is not bundled in this build. Install it with:'; \
                echo; echo '  brew install furkankly/tap/zoetrope'; \
                echo; echo 'https://github.com/furkankly/zoetrope'
                """
        }
        tabs.openGraph(command: command, session: session, alongside: alongside)
    }

    private func openInVSCode(_ path: String) {
        guard let application = Self.vsCodeURL else { return }
        NSWorkspace.shared.open([URL(fileURLWithPath: path)],
                                withApplicationAt: application,
                                configuration: NSWorkspace.OpenConfiguration())
    }

    /// Opens a new iTerm2 shell in the session's project directory.
    private func openInITerm2(_ directory: String) {
        ITerm2.open(directory: directory) { error in iTermError = error }
    }

    /// Opens a new shell in the session's project directory via a `.command` file.
    ///
    /// This used to drive Terminal with AppleScript, which needs an automation
    /// grant macOS will not give an ad-hoc signed app without a prompt — and
    /// when it was refused, the menu item simply did nothing. A double-clickable
    /// script needs no permission at all: Terminal is what opens `.command`.
    private func openInTerminalApp(_ directory: String) {
        let folder = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/ClaudeHub")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let script = folder.appendingPathComponent("open-directory-\(UUID().uuidString).command")
        let body = """
        #!/bin/zsh
        cd \(ClaudeSession.shellQuote(directory)) || exit 1
        exec zsh -l
        """
        do {
            try body.write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755],
                                                  ofItemAtPath: script.path)
        } catch {
            deleteError = "Could not write the Terminal script: \(error.localizedDescription)"
            return
        }
        NSWorkspace.shared.open(script)
    }
}

// MARK: - Tab bar

/// The chips of one pane, grouped by the project they belong to.
///
/// Tabs from four projects in one row are four projects' worth of names with
/// nothing to tell them apart; the sidebar has folders for exactly this reason.
/// So the strip keeps each project's tabs together, in the order the projects
/// were first opened, under the folder's own name.
private struct TabStrip: View {
    let pane: Int
    @EnvironmentObject var tabs: TabsModel
    @EnvironmentObject var store: SessionStore
    @ObservedObject var terminalManager = TerminalManager.shared
    @ObservedObject var accounts: AccountStore
    /// The chip the pointer is over while a tab is being dragged.
    @State private var landing: String?
    /// Each chip's frame in the strip, for working out where a drop between
    /// two chips belongs when the pointer is not squarely on one of them.
    @State private var frames: [String: CGRect] = [:]

    private func dropTarget(atX x: CGFloat, in list: [TerminalTab]) -> (id: String, after: Bool)? {
        let positioned = list.compactMap { tab in frames[tab.id].map { (tab.id, $0) } }
        guard let first = positioned.first else { return nil }
        if x < first.1.midX { return (first.0, false) }
        for (id, frame) in positioned where x < frame.maxX {
            return (id, x > frame.midX)
        }
        return positioned.last.map { ($0.0, true) }
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                    ForEach(tabs.orderedTabs(inPane: pane)) { tab in
                        TabChip(
                            tab: tab,
                            number: tabs.number(of: tab.id),
                            // Showing in this pane, and whether this pane is
                            // the one with the keyboard.
                            isActive: tabs.groupActive.indices.contains(pane)
                                && tabs.groupActive[pane] == tab.id,
                            hasFocus: tab.id == tabs.activeTabID,
                            activity: terminalManager.activity(of: tab.id),
                            accountLabel: accounts.effectiveLabel,
                            account: terminalManager.profile(of: tab),
                            accountIsLive: terminalManager.hasLaunched(tab.id),
                            activeAccount: accounts.activeProfile,
                            fellBackFrom: terminalManager.fallbackAccount(of: tab.id),
                            pending: terminalManager.pendingSwitch(of: tab.id),
                            limitNotice: terminalManager.limitNotices[tab.id],
                            activate: { tabs.show(tab.id) },
                            splitOff: { tabs.splitOff(tab.id) },
                            canSplit: tabs.canSplit,
                            restart: {
                                terminalManager.relaunch(tab)
                            },
                            resumeWith: { launch in
                                tabs.resume(tabID: tab.id, with: launch)
                                // Same as Resume With in the sidebar: pick up
                                // the new model's badge soon after launch.
                                store.refreshSoon(after: 0.8)
                                store.refreshSoon(after: 2.5)
                            },
                            close: { tabs.close(tab.id) },
                            modelBadge: tab.sessionID.flatMap { store.session(withID: $0)?.modelBadge },
                            modelLabel: tab.sessionID.flatMap { store.session(withID: $0)?.modelLabel }
                        )
                        // Drop a tab on one of its neighbours to put it there,
                        // so a project's tabs stand in the order the work is in
                        // rather than the order they were opened in. The chip
                        // is already draggable — that is what carries a tab to
                        // another pane — so this is the same drag, landing
                        // somewhere new.
                        .dropDestination(for: String.self) { ids, _ in
                            guard let id = ids.first else { return false }
                            return tabs.move(id, onto: tab.id)
                        } isTargeted: { landing = $0 ? tab.id : (landing == tab.id ? nil : landing) }
                        .overlay {
                            // The chip you are over is the place you are taking:
                            // a tab coming from the left slides in past it, one
                            // from the right in front of it, and either way this
                            // is where the pointer let go.
                            if landing == tab.id {
                                RoundedRectangle(cornerRadius: 6)
                                    .strokeBorder(Color.accentColor, lineWidth: 1.5)
                            }
                        }
                        .animation(.easeOut(duration: 0.12), value: landing)
                        .background(GeometryReader { proxy in
                            Color.clear.preference(key: TabFramePreferenceKey.self,
                                                   value: [tab.id: proxy.frame(in: .named("tabstrip"))])
                        })
                    }
            }
            .padding(.vertical, 5)
        }
        .coordinateSpace(name: "tabstrip")
        .onPreferenceChange(TabFramePreferenceKey.self) { frames = $0 }
        // The gaps between chips, and the empty stretch after the last one,
        // are part of the strip too: dropping there inserts at the nearest
        // edge instead of being refused.
        .dropDestination(for: String.self) { ids, location in
            guard let id = ids.first,
                  let target = dropTarget(atX: location.x, in: tabs.orderedTabs(inPane: pane)) else { return false }
            return tabs.move(id, relativeTo: target.id, after: target.after)
        }
    }
}

private struct TabFramePreferenceKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { $1 })
    }
}

private struct TabBarView: View {
    @EnvironmentObject var tabs: TabsModel
    @ObservedObject var terminalManager = TerminalManager.shared
    @ObservedObject var accounts: AccountStore

    var body: some View {
        // Just the tabs: the window controls live in the toolbar, the way
        // Safari keeps its buttons in the title bar rather than the tab row.
        HStack(spacing: 4) {
            TabStrip(pane: 0, accounts: accounts)
            Spacer(minLength: 4)
        }
        .padding(.horizontal, 8)
        .background(.bar)
    }
}

/// Find in the tab you are looking at.
///
/// For a conversation that means the transcript, not the screen: the results
/// are messages, so a match from three hours ago is as findable as one from a
/// minute ago. A terminal tab has no transcript, so there it drives SwiftTerm's
/// own search over the scrollback.
private struct FindBar: View {
    @Binding var term: String
    let matches: (index: Int, total: Int)
    let results: [TranscriptMatch]
    @Binding var selected: Int?
    /// Why the selected result could not be found in the terminal, if it could not.
    let jumpNote: String?
    let searchesTranscript: Bool
    let search: () -> Void
    let step: (Bool) -> Void
    let close: () -> Void

    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            field
            if !results.isEmpty {
                Divider()
                resultList
            }
        }
        .background(.bar)
        .onExitCommand(perform: close)
        .onChange(of: term) { _, _ in cache.map.removeAll() }
    }

    private var field: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            TextField(searchesTranscript ? "Find in this conversation" : "Find in this terminal",
                      text: $term)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .focused($focused)
                .onChange(of: term) { _, _ in search() }
                .onSubmit { step(true) }
                // ↑/↓ walk the results without leaving the field, the way
                // Spotlight and Xcode's find navigator do.
                .onKeyPress(.downArrow) { step(true); return .handled }
                .onKeyPress(.upArrow) { step(false); return .handled }
            if !term.isEmpty {
                Text(counter)
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(matches.total == 0 ? Color.orange : Color.secondary)
            }
            Button { step(false) } label: { Image(systemName: "chevron.up") }
                .help("Previous match (⇧⌘G)")
            Button { step(true) } label: { Image(systemName: "chevron.down") }
                .help("Next match (⌘G)")
            Button(action: close) { Image(systemName: "xmark") }
                .help("Close (esc)")
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .font(.system(size: 11, weight: .medium))
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .onAppear { focused = true }
    }

    private var counter: String {
        if matches.total == 0 { return "none" }
        return "\(matches.index) of \(matches.total)"
    }

    private var resultList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(results) { match in
                        row(match)
                            .id(match.id)
                        Divider().opacity(0.4)
                    }
                }
            }
            .frame(maxHeight: 220)
            .onChange(of: selected) { _, index in
                guard let index, results.indices.contains(index) else { return }
                withAnimation { proxy.scrollTo(results[index].id, anchor: .center) }
            }
        }
    }

    @ViewBuilder
    private func row(_ match: TranscriptMatch) -> some View {
        let isSelected = selected.map { results.indices.contains($0) && results[$0].id == match.id } ?? false
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(match.role)
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(match.role == "You" ? Color.accentColor : Color.secondary)
                if let date = match.date {
                    Text(date, format: .dateTime.day().month().hour().minute())
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                }
            }
            // Selected, the row opens up to the whole message — the reading
            // copy when the terminal cannot show the original. Idle rows show
            // an excerpt around the hit: laying out a whole paragraph to draw
            // two lines of it, as a selectable text view, is what dragged.
            if isSelected {
                Text(highlighted(match.full, key: "\(match.id)-full"))
                    .font(.system(size: 11))
                    .lineLimit(14)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            } else {
                Text(highlighted(excerpt(of: match.line), key: "\(match.id)"))
                    .font(.system(size: 11))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if isSelected, let jumpNote {
                Text(jumpNote)
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(isSelected ? Color.accentColor.opacity(0.14) : Color.clear)
        .contentShape(Rectangle())
        .clickable()
        .onTapGesture {
            selected = results.firstIndex { $0.id == match.id }
        }
    }

    /// Built once per result and term, not on every layout pass.
    private final class HighlightCache { var map: [String: AttributedString] = [:] }
    @State private var cache = HighlightCache()

    private func highlighted(_ text: String, key: String) -> AttributedString {
        let cacheKey = "\(term)|\(key)"
        if let hit = cache.map[cacheKey] { return hit }
        let built = highlighted(text)
        cache.map[cacheKey] = built
        return built
    }

    /// Up to ~220 characters around the first hit, so a paragraph-long line
    /// shows the part that matched rather than its opening words.
    private func excerpt(of line: String) -> String {
        guard line.count > 220 else { return line }
        let hit = line.range(of: term, options: .caseInsensitive)?.lowerBound ?? line.startIndex
        let start = line.index(hit, offsetBy: -60, limitedBy: line.startIndex) ?? line.startIndex
        let end = line.index(start, offsetBy: 220, limitedBy: line.endIndex) ?? line.endIndex
        var piece = String(line[start..<end])
        if start > line.startIndex { piece = "…" + piece }
        if end < line.endIndex { piece += "…" }
        return piece
    }

    /// The term picked out of the line, so a result can be read at a glance
    /// instead of hunted through.
    private func highlighted(_ line: String) -> AttributedString {
        var text = AttributedString(line)
        var cursor = text.startIndex
        while let found = text[cursor...].range(of: term, options: .caseInsensitive) {
            text[found].foregroundColor = .primary
            text[found].backgroundColor = .yellow.opacity(0.28)
            cursor = found.upperBound
            if cursor >= text.endIndex { break }
        }
        return text
    }
}

/// The handle between two panes: VS Code's blue line, and the cursor that says
/// it can be dragged.
private struct PaneDivider: View {
    let width: CGFloat
    let onChange: (CGFloat) -> Void
    let onEnd: () -> Void

    @State private var hovering = false
    @State private var dragging = false

    var body: some View {
        Rectangle()
            .fill(hovering || dragging ? Color.accentColor : Color.primary.opacity(0.14))
            .frame(width: width)
            .contentShape(Rectangle())
            .onHover { inside in
                hovering = inside
                if inside {
                    NSCursor.resizeLeftRight.set()
                } else if !dragging {
                    NSCursor.arrow.set()
                }
            }
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { value in
                        dragging = true
                        // Held through the drag: the pointer leaves the handle
                        // as soon as it moves, and the cursor should not.
                        NSCursor.resizeLeftRight.set()
                        onChange(value.translation.width)
                    }
                    .onEnded { _ in
                        dragging = false
                        onEnd()
                        if !hovering { NSCursor.arrow.set() }
                    }
            )
            .animation(.easeOut(duration: 0.12), value: hovering)
    }
}

private struct TabChip: View {
    let tab: TerminalTab
    /// `#N`: the ⌘N that jumps here.
    let number: Int?
    /// This is the tab its pane is showing.
    let isActive: Bool
    /// And that pane is the one you are typing in.
    let hasFocus: Bool
    let activity: TerminalActivity
    let accountLabel: String
    /// The saved account this tab runs as, nil for the signed-in one.
    let account: String?
    /// True once the tab is running, so the account is a fact, not a plan.
    let accountIsLive: Bool
    /// The account new sessions run as, so a tab can stay quiet when it matches
    /// and speak up when it does not.
    let activeAccount: String?
    /// Set when the tab wanted a saved account and had to start without it.
    let fellBackFrom: String?
    /// Set when the tab could not move to the new account yet, and why.
    let pending: (account: String, hold: TerminalManager.SwitchHold)?
    /// Set when this tab's account has run out, in the session's own words.
    let limitNotice: String?
    let activate: () -> Void
    let splitOff: () -> Void
    let canSplit: Bool
    let restart: () -> Void
    /// Restarts this conversation in place with the named launch profile.
    let resumeWith: (String) -> Void
    let close: () -> Void
    /// Actual model from the external script; the launch profile is fallback.
    var modelBadge: String? = nil
    var modelLabel: String? = nil

    @State private var hovering = false

    private var runsAs: String {
        return account.map { "Running as \($0)" } ?? "Running as the signed-in account"
    }

    var body: some View {
        HStack(spacing: 5) {
            // Everything but the close button is the drag handle: a chip that
            // is itself draggable spends the first click deciding whether you
            // meant to drag, and that click was meant for the ✕.
            content
                .contentShape(Rectangle())
                .draggable(tab.id)
            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.secondary)
                    // The glyph stays small; what you have to hit does not.
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // Four idle tabs are four crosses you are not going to press. The
            // space stays reserved either way, so nothing shifts under the
            // pointer as it arrives.
            .opacity(isActive || hovering ? 1 : 0)
            .allowsHitTesting(isActive || hovering)
            .help("Close tab (⌘W)")
        }
        .padding(.leading, 9)
        .padding(.trailing, 3)
        .padding(.vertical, 5)
        // Two levels, because a split window has two current tabs and only one
        // of them has the keyboard: the one you are typing in sits highest, the
        // other pane's current tab a step lower — which used to be drawn as an
        // idle tab, leaving that half of the window with nothing marked at all.
        // Neutral greys on purpose; the accent stays for selection and state.
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(hasFocus ? Color.primary.opacity(0.12)
                      : isActive ? Color.primary.opacity(0.07)
                      : hovering ? Color.primary.opacity(0.05) : Color.clear)
        )
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .contentShape(Rectangle())
        .clickable()
        .help("\(tab.cwd)\n\(runsAs)")
        .onTapGesture(perform: activate)
        .contextMenu {
            if canSplit {
                Button("Open Beside") { splitOff() }
            }
            if let sessionID = tab.sessionID {
                Button("Copy Session ID") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(sessionID, forType: .string)
                }
            }
            Text(fellBackFrom.map { "Wanted \($0) — running on the signed-in account" } ?? runsAs)
            if tab.isConversation, let launch = LaunchProfiles.resolve(tab.launchProfile) {
                Text("Launch command: \(launch.name)")
            }
            if tab.isConversation, LaunchProfiles.all.count > 1 {
                Menu("Resume With") {
                    ForEach(LaunchProfiles.all) { profile in
                        Button(profile.name) { resumeWith(profile.name) }
                    }
                }
            }
            Button(tab.isConversation
                   ? "Restart as \(accountLabel)"
                   : "Restart Tab") { restart() }
            Button("Close Tab") { close() }
        }
    }

    private var content: some View {
        HStack(spacing: 5) {
            if activity == .dead {
                Button(action: restart) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 9, weight: .bold))
                }
                .buttonStyle(.plain)
                .help("Session ended — restart")
            } else if tab.isChat {
                ActivityDot(activity: activity, size: 6)
                    .opacity(isActive || hasFocus || activity.pulses ? 1 : 0.55)
            } else {
                Image(systemName: "terminal")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            if tab.isOpenCode {
                AgentTag(agent: .opencode)
            } else if tab.isConversation {
                if let launch = LaunchProfiles.resolve(tab.launchProfile) {
                    let badge = (modelBadge ?? launch.badge).uppercased()
                    let help = modelLabel.map {
                        "\($0) — runs with \(launch.name): \(launch.command)"
                    } ?? "Runs with \(launch.name): \(launch.command)"
                    Text(badge)
                        .font(.system(size: 8, weight: .bold))
                        .padding(.horizontal, 3)
                        .padding(.vertical, 1)
                        .background(Color.accentColor.opacity(0.22), in: RoundedRectangle(cornerRadius: 3))
                        .help(help)
                } else {
                    AgentTag(agent: .claude)
                }
            }
            if let number {
                Text("#\(number)")
                    .font(.system(size: 10, weight: .semibold).monospacedDigit())
                    .foregroundStyle(isActive || hasFocus ? .primary : .tertiary)
                    .help(number <= 9 ? "⌘\(number)" : "")
            }
            Text(tab.title)
                .font(.callout)
                .foregroundStyle(isActive || hasFocus ? .primary : .secondary)
                .lineLimit(1)
                .frame(maxWidth: 180, alignment: .leading)
                .fixedSize(horizontal: true, vertical: false)
            if let limitNotice {
                Text(TerminalManager.resetTime(in: limitNotice).map { "limit · \($0)" } ?? "limit")
                    .font(.system(size: 9, weight: .semibold))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Color.red.opacity(0.22), in: Capsule())
                    .help("""
                        \(limitNotice)

                        This is the limit of \(account ?? "the signed-in account"), the \
                        account this tab started on. Another account may still have room \
                        — the account menu compares them.
                        """)
            } else if let pending {
                Text("→ \(TabsModel.shortLabel(pending.account))")
                    .font(.system(size: 9, weight: .semibold))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Color.orange.opacity(0.20), in: Capsule())
                    .help(Self.waitingHelp(pending.hold, account: pending.account))
            } else if let fellBackFrom {
                Text("signed in")
                    .font(.system(size: 9, weight: .semibold))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Color.orange.opacity(0.25), in: Capsule())
                    .help("""
                        This tab runs on the signed-in account: the saved token \
                        for \(fellBackFrom) could not be read. Fix it in the \
                        account menu, then restart the tab.
                        """)
            } else if let account, account != activeAccount {
                // Only when it differs from the account you are working on:
                // the same label on every tab is decoration, and it is the odd
                // one out you need to be able to spot.
                Text(TabsModel.shortLabel(account))
                    .font(.system(size: 9, weight: .semibold))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Color.accentColor.opacity(accountIsLive ? 0.22 : 0.10), in: Capsule())
                    .help(accountIsLive
                          ? "Running as \(account) — not the account you are on now"
                          : "Will start as \(account)")
            }
        }
    }

    /// Why a tab is still on its old account, and what lets it move.
    private static func waitingHelp(_ hold: TerminalManager.SwitchHold, account: String) -> String {
        switch hold {
        case .attachment:
            return """
                Waiting: the prompt holds content only this session \
                has — an image from Claude in Chrome, or a paste from \
                before ClaudeHub was watching this tab. Send or clear \
                it and this tab moves to \(account).
                """
        case .busy:
            return """
                Busy right now — this conversation moves to \
                \(account) and resumes as soon as it is done.
                """
        case .background(let work):
            return """
                Still running in the background: \(work.summary). \
                Restarting the session now would end them, so it stays on \
                its account until they are done, then moves to \(account). \
                A server it started keeps it here until you stop it (/tasks).
                """
        }
    }
}

/// The login URL a `claude auth` tab prints is hard-wrapped across three lines
/// and cmd-clicking it goes straight to the browser, so there is no way to just
/// copy it. This lifts it out whole.
private struct SignInLinkBar: View {
    let url: String
    @State private var copied = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "link")
                .font(.caption)
                .foregroundStyle(Color.accentColor)
            Text(url)
                .font(.system(size: 11).monospaced())
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            Spacer(minLength: 8)
            Button(copied ? "Copied" : "Copy Link") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(url, forType: .string)
                copied = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copied = false }
            }
            if let destination = URL(string: url) {
                Button("Open") { NSWorkspace.shared.open(destination) }
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.accentColor.opacity(0.10))
    }
}

/// One repository in the Changes section: what is in it, and the ways out of
/// ClaudeHub to look at it properly.
/// The fold for the sidebar's Changes section.
private struct ChangesHeader: View {
    let count: Int
    let files: Int
    let isExpanded: Bool
    let toggle: () -> Void

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "chevron.right")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.secondary)
                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                .frame(width: 12, height: 14)
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            Text("Changes")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            Text("\(count) repo\(count == 1 ? "" : "s") · \(files) file\(files == 1 ? "" : "s")")
                .font(.system(size: 10).monospacedDigit())
                .foregroundStyle(.tertiary)
            Spacer()
        }
        .padding(.top, 2)
        .contentShape(Rectangle())
        .onTapGesture(perform: toggle)
        .help(isExpanded ? "Fold the uncommitted changes" : "Show the uncommitted changes")
    }
}

private struct RepoRow: View {
    let repo: RepoStatus
    /// Seeing what is lying around and starting a session about it are the same
    /// thought, so they are one click apart.
    let newSession: () -> Void
    let openInEditor: () -> Void
    /// A file is worth opening on its own; the repository is the coarse answer.
    let openFile: (String) -> Void
    let showDiff: () -> Void
    /// The unified diff as git prints it, for when that is what you want.
    let showRawDiff: () -> Void
    let reveal: () -> Void
    let canOpenInEditor: Bool

    @State private var expanded = false

    private static let shown = 6

    // One row that grows, not a DisclosureGroup: inside a List that is a group
    // with a row of its own, which the sidebar has to keep in step with git.
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 5) {
                Button {
                    withAnimation(.easeOut(duration: 0.18)) { expanded.toggle() }
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .frame(width: 12, height: 14)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .padding(.top, 1)
                .help(expanded ? "Fold \(repo.name)" : "Show what changed in \(repo.name)")
                label
            }
            if expanded {
                details
                    .padding(.leading, 17)
            }
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(repo.files.prefix(Self.shown)) { file in
                HStack(spacing: 6) {
                    Text(file.mark)
                        .font(.system(size: 10, weight: .semibold).monospaced())
                        .foregroundStyle(Self.color(for: file.mark))
                        .frame(width: 9, alignment: .leading)
                    Text(file.path)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .contentShape(Rectangle())
                .clickable()
                .onTapGesture { openFile(file.path) }
                .help("\(file.path)\nClick to open this file in VS Code")
            }
            if repo.files.count > Self.shown {
                Text("+ \(repo.files.count - Self.shown) more")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
            // Three fit the sidebar; the Finder is a right-click away,
            // where a thing you reach for once a week belongs.
            HStack(spacing: 6) {
                Button("Session", action: newSession)
                    .help("New Claude session in \(repo.name)")
                Button("Diff", action: showDiff)
                    .help("The changes side by side, in a tab")
                if canOpenInEditor {
                    Button("VS Code", action: openInEditor)
                        .help("Open \(repo.name) in VS Code")
                }
            }
            .controlSize(.small)
            .buttonStyle(.bordered)
            .padding(.top, 3)
        }
        .padding(.top, 3)
        .padding(.bottom, 2)
    }

    private var label: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(repo.name)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                Text("\(repo.pending)")
                    .font(.system(size: 10, weight: .semibold).monospacedDigit())
                    .foregroundStyle(Color.pending)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.pending.opacity(0.14), in: Capsule())
            }
            HStack(spacing: 4) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 9, weight: .medium))
                Text(repo.branch)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("·")
                // An unpushed branch is the state you want to notice before
                // you close the laptop, so it does not read as an aside.
                Text(repo.syncLabel)
                    .foregroundStyle(repo.isUnpushed ? Color.pending : Color.secondary)
                if let age = repo.age {
                    Text("·")
                    Text(age)
                        .help("The oldest of these changes was written \(age) ago")
                }
            }
            .font(.system(size: 10))
            .foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
        .clickable()
        .onTapGesture { withAnimation(.easeOut(duration: 0.18)) { expanded.toggle() } }
        .help(repo.root)
        .contextMenu {
            Button("New Session in \(repo.name)", action: newSession)
            Button("Diff Side by Side", action: showDiff)
            Button("git diff in a Terminal", action: showRawDiff)
            if canOpenInEditor { Button("Open in VS Code", action: openInEditor) }
            Divider()
            Button("Reveal in Finder", action: reveal)
        }
    }

    private static func color(for mark: String) -> Color {
        switch mark {
        case "A": return .green
        case "D": return .red
        case "?": return .secondary
        case "U": return .pending
        default: return .pending
        }
    }
}

/// While a chat's name is being edited, the field stands where the title was
/// rather than beside a copy of the old name. macOS 14 cannot take the title
/// out of the toolbar, so there the field sits next to it.
private struct HidesTitle: ViewModifier {
    let hidden: Bool

    func body(content: Content) -> some View {
        if #available(macOS 15, *) {
            content.toolbar(removing: hidden ? .title : nil)
        } else {
            content
        }
    }
}

/// The agent a conversation is on, as a small monogram in front of its row.
private struct AgentTag: View {
    let agent: ChatAgent
    /// The model the session last answered with, when known.
    var model: String? = nil
    /// Display badge/label from the claude-session-models script, if present.
    var modelBadge: String? = nil
    var modelLabel: String? = nil

    private var lowered: String { model?.lowercased() ?? "" }
    private var isDeepSeek: Bool {
        if let modelBadge, !modelBadge.isEmpty { return modelBadge == "DF" || modelBadge == "DP" }
        return agent == .claude && lowered.contains("deepseek")
    }

    private var badge: String {
        if let modelBadge, !modelBadge.isEmpty { return modelBadge }
        guard isDeepSeek else { return agent.badge }
        return lowered.contains("pro") ? "DP" : "DF"
    }

    private var name: String {
        if let modelLabel, !modelLabel.isEmpty { return modelLabel }
        guard isDeepSeek else { return agent.name }
        return lowered.contains("pro") ? "DeepSeek Pro" : "DeepSeek Flash"
    }

    var body: some View {
        Text(badge)
            .font(.system(size: 8, weight: .bold))
            .foregroundStyle(color)
            .frame(width: 16, height: 12)
            .background(color.opacity(0.16), in: RoundedRectangle(cornerRadius: 3))
            .help(name)
    }

    private var color: Color {
        if isDeepSeek { return .green }
        switch agent {
        case .claude: return .orange
        case .opencode: return .blue
        }
    }
}

private struct SessionRow: View {
    let session: ClaudeSession
    /// The agent the conversation is on right now — Claude, unless it was
    /// handed to OpenCode.
    let agent: ChatAgent
    let activity: TerminalActivity
    let isHidden: Bool
    let isPinned: Bool

    var body: some View {
        HStack(spacing: 8) {
            AgentTag(agent: agent, model: session.model,
                     modelBadge: session.modelBadge, modelLabel: session.modelLabel)
            .frame(width: 16)
            .padding(.leading, 12)
            VStack(alignment: .leading, spacing: 2) {
                // The id after the name, because sessions started in the same
                // worktree share the name its branch gave them.
                HStack(spacing: 4) {
                    Text(session.title)
                        .lineLimit(1)
                    Text("@\(session.id.prefix(8))")
                        .font(.system(size: 9).monospaced())
                        .foregroundStyle(.tertiary)
                        .fixedSize()
                }
                Text(session.lastActivity, format: .relative(presentation: .named))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            // Says why this chat is sitting above older work it did not out-run.
            if isPinned {
                Image(systemName: "pin.fill")
                    .font(.caption2)
                    .foregroundStyle(Color.accentColor)
            }
            if isHidden {
                Image(systemName: "eye.slash")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if activity != .stopped {
                ActivityDot(activity: activity)
            }
        }
        .padding(.vertical, 1)
        .opacity(isHidden ? 0.55 : 1)
    }
}

/// A directory that only groups projects below it — no sessions ran in it.
private struct FolderRow: View {
    let label: String
    let path: String
    let count: Int
    let isExpanded: Bool
    let toggle: () -> Void

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "chevron.right")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.secondary)
                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                .frame(width: 12, height: 14)
            Image(systemName: isExpanded ? "folder" : "folder.fill")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Text("\(count)")
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.tertiary)
            Spacer()
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: toggle)
        .help(SidebarTree.abbreviate(path))
    }
}

private struct ProjectHeader<MenuContent: View>: View {
    let project: ClaudeProject
    let isExpanded: Bool
    let toggle: () -> Void
    /// The repositories this project folder covers — often several, since a
    /// folder you work in tends to hold a handful of them.
    let repos: [RepoStatus]
    let newSession: () -> Void
    /// The name the tree gives it, relative to the row above; nil for the folder name.
    var title: String? = nil
    /// Sessions in it and everything below it.
    var count: Int? = nil
    @ViewBuilder let menu: () -> MenuContent
    @State private var isHovering = false

    private var pending: Int { repos.reduce(0) { $0 + $1.pending } }

    /// One repository speaks for itself; several are counted, because there is
    /// no single branch to name.
    private var label: String {
        repos.count == 1 ? repos[0].branch : "\(repos.count) repos"
    }

    /// ~/Documents/… instead of the full /Users/… mouthful.
    static func abbreviate(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }

    private var tooltip: String {
        repos.map { repo in
            var state = repo.pending > 0 ? "\(repo.pending) uncommitted" : "clean"
            if let age = repo.age, repo.pending > 0 { state += ", oldest \(age)" }
            return "\(repo.name) · \(repo.branch) · \(state) · \(repo.syncLabel)"
        }.joined(separator: "\n")
    }

    var body: some View {
        HStack(alignment: .top, spacing: 5) {
            Button(action: toggle) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .frame(width: 12, height: 14)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .padding(.top, 1)
            .help(isExpanded ? "Fold \(project.name)" : "Show \(project.name)'s sessions")
            // The folder is the real thing: drag it into Finder, Terminal or a
            // file dialog and the project's path travels with it.
            Image(systemName: "folder.fill")
                .font(.system(size: 11))
                .foregroundStyle(Color.accentColor)
                .draggable(URL(fileURLWithPath: project.path))
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(title ?? project.name)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text("\(count ?? project.sessions.count)")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                Text(Self.abbreviate(project.path))
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 6)
            if !repos.isEmpty {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 9, weight: .medium))
                    Text(label)
                        .font(.system(size: 10))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if pending > 0 {
                        Text("\(pending)")
                            .font(.system(size: 10, weight: .semibold).monospacedDigit())
                            .foregroundStyle(Color.pending)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.pending.opacity(0.14), in: Capsule())
                    }
                }
                .foregroundStyle(.tertiary)
                .frame(maxWidth: 150, alignment: .trailing)
                .help(tooltip)
            }
            Button(action: newSession) {
                Image(systemName: "plus.circle")
                    .font(.system(size: 12))
            }
            .buttonStyle(.borderless)
            .clickable()
            .opacity(isHovering ? 1 : 0)
            // Keeps the button clear of the sidebar scroll bar.
            .padding(.trailing, 8)
            .help("New Claude session in \(project.name)")
        }
        .padding(.top, 8)
        .padding(.bottom, 2)
        .contentShape(Rectangle())
        // Deferred: setting state straight from a hover callback mutates the
        // row while AppKit is still laying the table out.
        .onHover { hovering in
            DispatchQueue.main.async { isHovering = hovering }
        }
        .help(project.path)
        .contextMenu { menu() }
    }
}


/// Tells a running transcript search that its answer is no longer wanted.
/// A plain flag: the worst a race can do is one extra line read.
final class SearchToken: @unchecked Sendable {
    var cancelled = false
}

/// View → Sidebar Order.
enum SidebarOrder: String {
    /// Folders by path, sessions newest-started first: rows stay put.
    case fixed
    /// Most recent activity first: what you just used rises to the top.
    case recent
    static let key = "sidebarOrder"
}

private extension Array where Element == ClaudeProject {
    /// A repository listed in the sidebar shows its worktrees too, even ones
    /// with no session yet, so the row's + starts the first one. They sit
    /// under the repository in the tree when they live inside it
    /// (`.claude/worktrees/…`).
    func appendingWorktrees(_ worktreesByRoot: [String: [String]]) -> [ClaudeProject] {
        let shown = Set(map(\.path))
        var result = self
        var added = Set<String>()
        for project in self {
            for path in worktreesByRoot[project.path] ?? []
            where !shown.contains(path) && added.insert(path).inserted {
                result.append(ClaudeProject(id: path, name: (path as NSString).lastPathComponent,
                                            path: path, sessions: []))
            }
        }
        return result
    }
}

/// A sidebar click that found the session running outside ClaudeHub.
private struct Takeover {
    let session: ClaudeSession
    let occupants: [LiveClaudeSession.Occupant]
    var profile: String? = nil
    var signedIn: Bool = false
    var launch: String? = nil
}


/// Voice input plumbing shared by the menu shortcut, the toolbar mic and the
/// floating mark — kept out of ContentView.body so the type-checker keeps up.
private struct VoiceStateModifier: ViewModifier {
    @ObservedObject var voice: VoiceInputModel
    let shortcut: () -> Void

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .showVoiceInput)) { _ in
                shortcut()
            }
            .alert(voice.error != nil ? "Voice input failed" : "Voice input", isPresented: Binding(
                get: { voice.error != nil || voice.notice != nil },
                set: { if !$0 { voice.error = nil; voice.notice = nil } }
            )) {
                Button("OK", role: .cancel) { voice.error = nil; voice.notice = nil }
            } message: {
                Text(voice.error ?? voice.notice ?? "")
            }
    }
}
