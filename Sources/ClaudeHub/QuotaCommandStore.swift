import AppKit
import Combine
import Foundation
import SwiftUI

enum QuotaProvider: String, CaseIterable, Identifiable {
    case claude
    case codex
    case deepSeek

    var id: String { rawValue }
    var commandName: String {
        switch self {
        case .claude: "Claude"
        case .codex: "Codex"
        case .deepSeek: "DeepSeek"
        }
    }
    var badge: String {
        switch self {
        case .claude: "CL"
        case .codex: "CX"
        case .deepSeek: "DS"
        }
    }
}

struct QuotaCommandResult {
    var summary: String
    var details: String
    var readAt: Date
    var sourceNote: String?
    var error: String?
}

/// Runs the user's private quota commands; ClaudeHub contains no provider API
/// endpoints or credentials. The command output schema is deliberately fixed.
final class QuotaCommandStore: ObservableObject {
    static let shared = QuotaCommandStore()
    static let commandsKey = "quotaCommands"
    static let refreshIntervalKey = "quotaRefreshIntervalMinutes"
    static let refreshIntervals = [1, 2, 5, 10]
    static let defaults = """
    Claude = run-claude-quota --json
    Codex = run-codex-quota --json
    DeepSeek = run-deepseek-quota --json
    """

    @Published private(set) var results: [QuotaProvider: QuotaCommandResult] = [:]
    @Published private(set) var isRefreshing = false

    private var timer: Timer?
    private var lastRefresh: Date?

    private init() {}

    static var refreshIntervalMinutes: Int {
        let stored = UserDefaults.standard.integer(forKey: refreshIntervalKey)
        return refreshIntervals.contains(stored) ? stored : 5
    }

    static var commandText: String {
        UserDefaults.standard.string(forKey: commandsKey) ?? defaults
    }

    static func command(for provider: QuotaProvider, in text: String = commandText) -> String? {
        for line in text.split(separator: "\n") {
            let line = line.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#"),
                  let equals = line.firstIndex(of: "=") else { continue }
            let name = line[..<equals].trimmingCharacters(in: .whitespaces)
            guard name.caseInsensitiveCompare(provider.commandName) == .orderedSame else { continue }
            let command = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            return command.isEmpty ? nil : command
        }
        return nil
    }

    static func prompt() {
        let alert = NSAlert()
        alert.messageText = "Quota Commands"
        alert.informativeText = """
        One command per line: Provider = command. ClaudeHub sources ~/.shrc \
        before running each command. Commands must print one JSON object to \
        stdout using the existing Claude, Codex, or DeepSeek quota schema.
        """
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 480, height: 112))
        let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 480, height: 112))
        field.string = commandText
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
        UserDefaults.standard.set(field.string, forKey: commandsKey)
    }

    func startPolling() {
        guard timer == nil else { return }
        schedulePollingTimer()
        refresh()
    }

    func configurePolling(minutes: Int) {
        guard Self.refreshIntervals.contains(minutes) else { return }
        UserDefaults.standard.set(minutes, forKey: Self.refreshIntervalKey)
        guard timer != nil else { return }
        timer?.invalidate()
        schedulePollingTimer()
    }

    private func schedulePollingTimer() {
        timer = Timer.scheduledTimer(withTimeInterval: TimeInterval(Self.refreshIntervalMinutes * 60), repeats: true) { [weak self] _ in
            guard NSApplication.shared.isActive else { return }
            self?.refresh()
        }
    }

    func refreshIfStale() {
        guard lastRefresh.map({ Date().timeIntervalSince($0) >= 60 }) ?? true else { return }
        refresh()
    }

    func refresh() {
        guard !isRefreshing else { return }
        isRefreshing = true
        lastRefresh = Date()

        let commands = Dictionary(uniqueKeysWithValues: QuotaProvider.allCases.map {
            ($0, Self.command(for: $0))
        })
        let group = DispatchGroup()
        let lock = NSLock()
        var fetched: [QuotaProvider: Result<QuotaCommandResult, Error>] = [:]

        for provider in QuotaProvider.allCases {
            group.enter()
            DispatchQueue.global(qos: .utility).async {
                let outcome: Result<QuotaCommandResult, Error>
                if let command = commands[provider] ?? nil {
                    outcome = Result { try Self.run(command, for: provider) }
                } else {
                    outcome = .failure(QuotaCommandError("No command configured for \(provider.commandName)."))
                }
                lock.lock()
                fetched[provider] = outcome
                lock.unlock()
                group.leave()
            }
        }

        group.notify(queue: .main) { [weak self] in
            guard let self else { return }
            for provider in QuotaProvider.allCases {
                switch fetched[provider] {
                case .success(let result):
                    self.results[provider] = result
                case .failure(let error):
                    let message = (error as? QuotaCommandError)?.message ?? error.localizedDescription
                    if var previous = self.results[provider] {
                        previous.error = message
                        self.results[provider] = previous
                    } else {
                        self.results[provider] = QuotaCommandResult(
                            summary: "Unavailable",
                            details: message,
                            readAt: Date(),
                            sourceNote: nil,
                            error: message
                        )
                    }
                case .none:
                    break
                }
            }
            self.isRefreshing = false
        }
    }

    private static func run(_ command: String, for provider: QuotaProvider) throws -> QuotaCommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lc", "source \"$HOME/.shrc\" >/dev/null 2>&1; \(command)"]
        process.standardError = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        try process.run()

        let timeout = DispatchWorkItem {
            if process.isRunning { process.terminate() }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 25, execute: timeout)
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        timeout.cancel()

        guard process.terminationStatus == 0 else {
            throw QuotaCommandError("\(provider.commandName) quota command failed (exit \(process.terminationStatus)).")
        }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw QuotaCommandError("\(provider.commandName) quota command did not return a JSON object.")
        }
        return try parse(provider, object)
    }

    private static func parse(_ provider: QuotaProvider, _ object: [String: Any]) throws -> QuotaCommandResult {
        let now = Date()
        switch provider {
        case .claude:
            var windows: [(String, Double, Date?)] = []
            if let limits = object["limits"] as? [[String: Any]] {
                for (kind, label) in [("session", "5h"), ("weekly_all", "7d")] {
                    guard let item = limits.first(where: { ($0["kind"] as? String) == kind }),
                          let used = number(item["percent_precise"]) ?? number(item["percent"]) else { continue }
                    windows.append((label, used, date(item["resets_at"])))
                }
            }
            if windows.isEmpty {
                for (key, label) in [("five_hour", "5h"), ("seven_day", "7d")] {
                    guard let item = object[key] as? [String: Any],
                          let used = number(item["utilization_precise"]) ?? number(item["utilization"]) else { continue }
                    windows.append((label, used * 100, date(item["resets_at"])))
                }
            }
            guard !windows.isEmpty else { throw QuotaCommandError("Claude JSON has no supported usage windows.") }
            return makeResult(windows: windows, now: now)

        case .codex:
            let live = object["rate_limit"] as? [String: Any]
            let snapshot = (object["rate_limits"] as? [String: Any]) ?? object
            let values = live ?? snapshot
            var windows: [(String, Double, Date?)] = []
            for (key, fallbackLabel) in [("primary_window", "5h"), ("secondary_window", "7d")] {
                guard let item = values[key] as? [String: Any],
                      let used = number(item["used_percent"]) else { continue }
                let duration = number(item["limit_window_seconds"]).map { $0 / 60 }
                    ?? number(item["window_minutes"])
                let label = duration.map(windowLabel(minutes:)) ?? fallbackLabel
                windows.append((label, used, date(item["reset_at"] ?? item["resets_at"])))
            }
            // Older Codex snapshots store windows directly as primary/secondary.
            if windows.isEmpty {
                for (key, fallbackLabel) in [("primary", "5h"), ("secondary", "7d")] {
                    guard let item = values[key] as? [String: Any],
                          let used = number(item["used_percent"]) else { continue }
                    let label = number(item["window_minutes"]).map(windowLabel(minutes:)) ?? fallbackLabel
                    windows.append((label, used, date(item["resets_at"])))
                }
            }
            guard !windows.isEmpty else { throw QuotaCommandError("Codex JSON has no supported rate-limit windows.") }
            let note = live == nil ? "Codex session snapshot; may be stale." : nil
            return makeResult(windows: windows, now: now, sourceNote: note)

        case .deepSeek:
            guard let balances = object["balance_infos"] as? [[String: Any]], !balances.isEmpty else {
                throw QuotaCommandError("DeepSeek JSON has no balance information.")
            }
            let values = balances.compactMap { item -> String? in
                guard let currency = item["currency"] as? String,
                      let total = item["total_balance"] else { return nil }
                return "\(currency) \(string(total))"
            }
            guard !values.isEmpty else { throw QuotaCommandError("DeepSeek JSON has no readable balances.") }
            let unavailable = (object["is_available"] as? Bool) == false
            let summary = values.joined(separator: " · ") + (unavailable ? " · insufficient" : "")
            return QuotaCommandResult(
                summary: summary,
                details: "DeepSeek API balance. \(unavailable ? "The balance is not currently sufficient for API calls." : "Available for API calls.")",
                readAt: now,
                sourceNote: nil,
                error: nil
            )
        }
    }

    private static func makeResult(windows: [(String, Double, Date?)],
                                   now: Date,
                                   sourceNote: String? = nil) -> QuotaCommandResult {
        let summary = windows.map { label, used, _ in
            "\(label) \(String(format: "%.1f", used))% used"
        }.joined(separator: " · ")
        let resets = windows.compactMap { label, _, reset in
            reset.map { "\(label) resets \(DateFormatter.localizedString(from: $0, dateStyle: .short, timeStyle: .short))" }
        }
        let details = ([windows.map { "\($0.0): \(String(format: "%.1f", $0.1))% used" }.joined(separator: "; ")] + resets + [sourceNote].compactMap { $0 })
            .joined(separator: "\n")
        return QuotaCommandResult(summary: summary, details: details, readAt: now, sourceNote: sourceNote, error: nil)
    }

    private static func windowLabel(minutes: Double) -> String {
        if minutes >= 10_000 { return "7d" }
        if minutes >= 240 { return "5h" }
        return "\(Int(minutes))m"
    }

    private static func number(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        if let text = value as? String { return Double(text) }
        return nil
    }

    private static func string(_ value: Any) -> String {
        if let text = value as? String { return text }
        return String(describing: value)
    }

    private static func date(_ value: Any?) -> Date? {
        if let seconds = number(value) {
            return Date(timeIntervalSince1970: seconds)
        }
        guard let text = value as? String else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: text) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: text)
    }
}

private struct QuotaCommandError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

struct QuotaSidebarView: View {
    @ObservedObject var store: QuotaCommandStore

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(QuotaProvider.allCases) { provider in
                row(provider)
            }
            HStack(spacing: 5) {
                Spacer()
                if let newest = store.results.values.map(\.readAt).max() {
                    Text("Updated \(newest, style: .relative)")
                        .lineLimit(1)
                } else {
                    Text("Usage")
                }
                Button {
                    store.refresh()
                } label: {
                    if store.isRefreshing {
                        ProgressView().controlSize(.mini).frame(width: 12, height: 12)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 10, weight: .medium))
                    }
                }
                .buttonStyle(.borderless)
                .disabled(store.isRefreshing)
                .help("Refresh Claude, Codex, and DeepSeek usage")
            }
            .font(.system(size: 9))
            .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 12)
        .padding(.top, 7)
        .padding(.bottom, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .top) { Divider() }
    }

    private func row(_ provider: QuotaProvider) -> some View {
        let result = store.results[provider]
        return HStack(spacing: 6) {
            Text(provider.badge)
                .font(.system(size: 9, weight: .bold, design: .rounded))
                .foregroundStyle(providerColor(provider))
                .frame(width: 22, alignment: .leading)
            Text(result?.summary ?? (store.isRefreshing ? "Checking…" : "—"))
                .font(.system(size: 10, weight: .medium).monospacedDigit())
                .foregroundStyle(result?.error == nil ? Color.primary.opacity(0.82) : Color.orange)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
            if result?.error != nil {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.red.opacity(0.9))
                    .help("\(provider.commandName) quota failed: \(result?.error ?? "")")
            }
        }
        .contentShape(Rectangle())
        .help(helpText(provider, result))
    }

    private func helpText(_ provider: QuotaProvider, _ result: QuotaCommandResult?) -> String {
        if let error = result?.error {
            return "\(provider.commandName) quota failed: \(error)"
        }
        return result?.details ?? "\(provider.commandName) quota"
    }

    private func providerColor(_ provider: QuotaProvider) -> Color {
        switch provider {
        case .claude: .orange
        case .codex: .green
        case .deepSeek: .blue
        }
    }
}
