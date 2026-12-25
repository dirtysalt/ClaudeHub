import AVFoundation
import AppKit
import Foundation
import SwiftUI

/// Streams microphone audio to OpenAI's Realtime transcription session
/// (`gpt-realtime-whisper`): words appear while speaking and the final
/// transcript lands shortly after recording stops.
final class RealtimeSession {
    private let queue = DispatchQueue(label: "be.optimize.claudehub.realtime")
    private let urlSession: URLSession
    private let task: URLSessionWebSocketTask
    private let model: String
    private let delay: String
    private let language: String?
    private var ready = false
    private var closed = false
    private var sending = false
    private var outbox: [String] = []
    private var deltaText = ""

    var onDelta: ((String) -> Void)?
    var onCompleted: ((String) -> Void)?
    var onError: ((String) -> Void)?

    init(key: String, model: String = "gpt-realtime-whisper", delay: String = "low",
         language: String? = "zh") {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        urlSession = URLSession(configuration: configuration)
        var request = URLRequest(url: URL(string: "wss://api.openai.com/v1/realtime?intent=transcription")!)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        task = urlSession.webSocketTask(with: request)
        self.model = model
        self.delay = delay
        self.language = language
    }

    func start() {
        task.resume()
        queue.async { [weak self] in
            guard let self else { return }
            var transcription: [String: Any] = ["model": self.model, "delay": self.delay]
            if let language = self.language { transcription["language"] = language }
            let update: [String: Any] = [
                "type": "session.update",
                "session": [
                    "type": "transcription",
                    "audio": [
                        "input": [
                            "format": ["type": "audio/pcm", "rate": 24000],
                            "transcription": transcription,
                            "turn_detection": NSNull(),
                        ]
                    ],
                ],
            ]
            if let text = Self.jsonString(update) {
                self.task.send(.string(text)) { [weak self] error in
                    guard let self, let error else { return }
                    self.queue.async { self.fail("OpenAI Realtime: \(error.localizedDescription)") }
                }
            }
            self.receiveNext()
            self.queue.asyncAfter(deadline: .now() + 8) { [weak self] in
                guard let self, !self.ready, !self.closed else { return }
                self.fail("Timed out connecting to OpenAI Realtime.")
            }
        }
    }

    func append(audioBase64: String) {
        queue.async { [weak self] in
            guard let self, !self.closed else { return }
            if let text = Self.jsonString(["type": "input_audio_buffer.append", "audio": audioBase64]) {
                self.enqueue(text)
            }
        }
    }

    func commit() {
        queue.async { [weak self] in
            guard let self, !self.closed else { return }
            if let text = Self.jsonString(["type": "input_audio_buffer.commit"]) {
                self.enqueue(text)
            }
        }
    }

    func close() {
        queue.async { [weak self] in
            guard let self, !self.closed else { return }
            self.closed = true
            self.outbox.removeAll()
            self.task.cancel(with: .normalClosure, reason: nil)
            self.urlSession.invalidateAndCancel()
        }
    }

    private func enqueue(_ text: String) {
        outbox.append(text)
        drain()
    }

    private func drain() {
        guard ready, !closed, !sending, !outbox.isEmpty else { return }
        sending = true
        let text = outbox.removeFirst()
        task.send(.string(text)) { [weak self] error in
            guard let self else { return }
            self.queue.async {
                self.sending = false
                if let error {
                    self.fail("OpenAI Realtime send failed: \(error.localizedDescription)")
                    return
                }
                self.drain()
            }
        }
    }

    private func receiveNext() {
        task.receive { [weak self] result in
            guard let self else { return }
            self.queue.async {
                guard !self.closed else { return }
                switch result {
                case .failure(let error):
                    self.fail("OpenAI Realtime: \(error.localizedDescription)")
                case .success(let message):
                    self.handle(message)
                    self.receiveNext()
                }
            }
        }
    }

    private func handle(_ message: URLSessionWebSocketTask.Message) {
        guard case .string(let text) = message,
              let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String else { return }
        switch type {
        case "session.updated":
            ready = true
            drain()
        case "conversation.item.input_audio_transcription.delta":
            if let delta = object["delta"] as? String {
                deltaText += delta
                let full = deltaText
                DispatchQueue.main.async { [weak self] in self?.onDelta?(full) }
            }
        case "conversation.item.input_audio_transcription.completed":
            let transcript = object["transcript"] as? String ?? deltaText
            DispatchQueue.main.async { [weak self] in self?.onCompleted?(transcript) }
        case "conversation.item.input_audio_transcription.failed", "error":
            let detail = (object["error"] as? [String: Any])?["message"] as? String
            fail(detail ?? "OpenAI transcription failed.")
        default:
            break
        }
    }

    private func fail(_ message: String) {
        guard !closed else { return }
        closed = true
        outbox.removeAll()
        task.cancel(with: .normalClosure, reason: nil)
        urlSession.invalidateAndCancel()
        DispatchQueue.main.async { [weak self] in self?.onError?(message) }
    }

    private static func jsonString(_ object: [String: Any]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

@MainActor
final class VoiceInputModel: NSObject, ObservableObject {
    enum Phase: Equatable {
        case idle
        case recording
        case transcribing
    }

    @Published var draft = ""
    @Published private(set) var phase: Phase = .idle
    @Published var error: String?
    @Published private(set) var recordingStartedAt: Date?
    /// Counts successful transcriptions, so the input is inserted once.
    @Published private(set) var completedTranscriptions = 0
    /// Current microphone loudness, 0...1, for the recording waveform.
    @Published private(set) var level: Double = 0
    /// Words streaming in while speaking.
    @Published private(set) var partial = ""

    private var engine: AVAudioEngine?
    private var converter: AVAudioConverter?
    private var tapInstalled = false
    private var session: RealtimeSession?
    private var prewarmed: RealtimeSession?
    private var apiKey: String?
    private var resolvingKey = false
    private var finishTimer: Timer?
    /// Bumped whenever a recording ends or is cancelled, so late callbacks
    /// from an old session are ignored.
    private var generation = 0
    private var latestText = ""

    var toggleTitle: String {
        switch phase {
        case .recording: return "Stop and transcribe"
        case .transcribing: return "Transcribing"
        case .idle: return "Start recording"
        }
    }

    func toggleRecording() {
        switch phase {
        case .recording: stopAndTranscribe()
        case .idle: startRecording()
        case .transcribing: break
        }
    }

    /// Opens a websocket ahead of time so the first words do not wait on the
    /// handshake. Called once when the window appears.
    func warmUp() {
        guard apiKey == nil, !resolvingKey else { return }
        resolvingKey = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let key = Self.readAPIKey()
            DispatchQueue.main.async {
                guard let self else { return }
                self.resolvingKey = false
                self.apiKey = key
                if key != nil { self.prewarmConnection() }
            }
        }
    }

    func startRecording() {
        guard phase == .idle else { return }
        error = nil
        requestMicrophonePermission { [weak self] granted in
            guard let self else { return }
            guard granted else {
                self.error = "Microphone access is off. Allow ClaudeHub in System Settings → Privacy & Security → Microphone."
                return
            }
            if let key = self.apiKey {
                self.startAudio(with: key)
            } else {
                self.resolveKeyThenStart()
            }
        }
    }

    private func resolveKeyThenStart() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let key = Self.readAPIKey()
            DispatchQueue.main.async {
                guard let self else { return }
                self.apiKey = key
                guard let key else {
                    self.error = "No OPENAI_API_KEY found in the environment or ~/.private/files/dev.rc."
                    return
                }
                self.startAudio(with: key)
            }
        }
    }

    private func requestMicrophonePermission(_ done: @escaping (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            done(true)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                DispatchQueue.main.async { done(granted) }
            }
        default:
            done(false)
        }
    }

    private func makeSession(key: String) -> RealtimeSession {
        let realtime = RealtimeSession(key: key)
        realtime.start()
        return realtime
    }

    private func prewarmConnection() {
        guard prewarmed == nil, phase == .idle, let key = apiKey else { return }
        let realtime = makeSession(key: key)
        realtime.onError = { [weak self, weak realtime] _ in
            DispatchQueue.main.async {
                guard let self, let realtime, self.prewarmed === realtime else { return }
                self.prewarmed = nil
            }
        }
        prewarmed = realtime
    }

    private func startAudio(with key: String) {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            error = "No microphone input was found."
            return
        }
        guard let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24000,
                                         channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: inputFormat, to: target) else {
            error = "Could not prepare audio for transcription."
            return
        }

        let realtime: RealtimeSession
        if let existing = prewarmed {
            realtime = existing
            prewarmed = nil
        } else {
            realtime = makeSession(key: key)
        }

        generation += 1
        let token = generation
        latestText = ""
        partial = ""
        level = 0

        realtime.onDelta = { [weak self] text in
            guard let self, self.generation == token, self.phase != .idle else { return }
            self.latestText = text
            self.partial = text
        }
        realtime.onCompleted = { [weak self] transcript in
            guard let self, self.generation == token else { return }
            self.complete(with: transcript.isEmpty ? self.latestText : transcript)
        }
        realtime.onError = { [weak self] message in
            guard let self, self.generation == token else { return }
            if self.phase == .transcribing, !self.latestText.isEmpty {
                self.complete(with: self.latestText)
            } else {
                self.failRecording(message)
            }
        }
        session = realtime

        let ratio = target.sampleRate / inputFormat.sampleRate
        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] buffer, _ in
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
            if let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) {
                var conversionError: NSError?
                var used = false
                let status = converter.convert(to: out, error: &conversionError) { _, outStatus in
                    if used {
                        outStatus.pointee = .noDataNow
                        return nil
                    }
                    used = true
                    outStatus.pointee = .haveData
                    return buffer
                }
                if status != .error, out.frameLength > 0, let samples = out.int16ChannelData?[0] {
                    let data = Data(bytes: samples, count: Int(out.frameLength) * MemoryLayout<Int16>.size)
                    realtime.append(audioBase64: data.base64EncodedString())
                }
            }
            if let channel = buffer.floatChannelData?[0] {
                let frames = Int(buffer.frameLength)
                if frames > 0 {
                    var sum: Float = 0
                    for index in 0..<frames {
                        let sample = channel[index]
                        sum += sample * sample
                    }
                    let rms = sqrt(sum / Float(frames))
                    DispatchQueue.main.async { self?.noteMeter(rms) }
                }
            }
        }
        tapInstalled = true

        do {
            engine.prepare()
            try engine.start()
        } catch {
            failRecording("Could not start recording: \(error.localizedDescription)")
            return
        }

        self.engine = engine
        self.converter = converter
        recordingStartedAt = Date()
        phase = .recording
    }

    private func noteMeter(_ rms: Float) {
        // Speech sits around 0.02...0.2 RMS; scale that to 0...1 and smooth a
        // little so the bars move naturally.
        let target = Double(max(0, min(1, rms * 10)))
        level = level * 0.6 + target * 0.4
    }

    func stopAndTranscribe() {
        guard phase == .recording else { return }
        phase = .transcribing
        teardownAudio(keepSession: true)
        session?.commit()

        // The final result normally lands right away; if it does not, use the
        // last streamed words instead of making the user wait.
        let fallback = latestText
        let token = generation
        finishTimer?.invalidate()
        let timer = Timer(timeInterval: 6.0, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.generation == token, self.phase == .transcribing else { return }
                self.complete(with: fallback)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        finishTimer = timer
    }

    /// Stops everything without inserting anything.
    func cancel() {
        generation += 1
        teardownAudio(keepSession: false)
        phase = .idle
        error = nil
        prewarmConnection()
    }

    private func complete(with text: String) {
        generation += 1
        teardownAudio(keepSession: false)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        phase = .idle
        prewarmConnection()
        guard !trimmed.isEmpty else { return }
        draft = trimmed
        completedTranscriptions += 1
    }

    private func failRecording(_ message: String) {
        generation += 1
        teardownAudio(keepSession: false)
        phase = .idle
        error = message
        prewarmConnection()
    }

    private func teardownAudio(keepSession: Bool) {
        finishTimer?.invalidate()
        finishTimer = nil
        if tapInstalled, let engine {
            engine.inputNode.removeTap(onBus: 0)
        }
        tapInstalled = false
        engine?.stop()
        engine = nil
        converter = nil
        if !keepSession {
            session?.close()
            session = nil
            partial = ""
        }
        recordingStartedAt = nil
        level = 0
    }

    nonisolated private static func readAPIKey() -> String? {
        if let value = ProcessInfo.processInfo.environment["OPENAI_API_KEY"]?
            .trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
            return value
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lc", "source \"$HOME/.shrc\" >/dev/null 2>&1; printf %s \"$OPENAI_API_KEY\""]
        process.standardError = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        do { try process.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let value = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        return value
    }
}

/// The little compose box anchored to the mic button in the toolbar.
struct VoiceInputPanel: View {
    @ObservedObject var model: VoiceInputModel
    /// `submit == true` also presses Return to send the prompt.
    let insert: (String, Bool) -> Void
    let close: () -> Void

    @FocusState private var editorFocused: Bool

    private var trimmed: String {
        model.draft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canSubmit: Bool {
        model.phase == .idle && !trimmed.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    model.toggleRecording()
                } label: {
                    Image(systemName: model.phase == .recording ? "stop.fill" : "mic.fill")
                        .frame(width: 16, height: 16)
                }
                .buttonStyle(.borderedProminent)
                .tint(model.phase == .recording ? Color.red : Color.accentColor)
                .disabled(model.phase == .transcribing)
                .help("\(model.toggleTitle) (⌃⌘M)")

                status
                Spacer(minLength: 0)
                if model.phase == .transcribing {
                    ProgressView()
                        .controlSize(.small)
                }
            }

            TextEditor(text: $model.draft)
                .font(.system(size: 13))
                .frame(height: 88)
                .padding(4)
                .background(Color(nsColor: .textBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay {
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(Color.secondary.opacity(0.25))
                }
                .focused($editorFocused)
                .onKeyPress(.return, phases: .down) { press in
                    if press.modifiers.contains(.shift) { return .ignored }
                    if press.modifiers.contains(.command) {
                        submit(send: true)
                    } else {
                        submit(send: false)
                    }
                    return .handled
                }
                .onKeyPress(.escape, phases: .down) { _ in
                    dismiss()
                    return .handled
                }

            HStack(spacing: 8) {
                Text("↩ Insert · ⌘↩ Insert & Send · esc Cancel · ⌃⌘M Record")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Button("Insert") { submit(send: false) }
                    .disabled(!canSubmit)
                    .help("Put the text in the terminal prompt without pressing Return (↩)")
                Button("Send") { submit(send: true) }
                    .disabled(!canSubmit)
                    .help("Put the text in the terminal prompt and press Return (⌘↩)")
            }
            .controlSize(.small)

            if let error = model.error {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(width: 400)
        .onAppear { editorFocused = true }
    }

    @ViewBuilder
    private var status: some View {
        switch model.phase {
        case .recording:
            TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                HStack(spacing: 6) {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 7, height: 7)
                    Text("Recording \(elapsed)")
                        .font(.system(size: 12, weight: .medium))
                        .monospacedDigit()
                }
            }
        case .transcribing:
            Text("Transcribing…")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        case .idle:
            Text(trimmed.isEmpty ? "Click the mic and speak" : "Transcribed — edit it, then insert or send")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
    }

    private var elapsed: String {
        let seconds = Int(Date().timeIntervalSince(model.recordingStartedAt ?? Date()))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    private func submit(send: Bool) {
        guard canSubmit else { return }
        insert(trimmed, send)
        model.draft = ""
        close()
    }

    private func dismiss() {
        model.cancel()
        close()
    }
}

/// The small mic mark in the corner of the focused terminal pane: idle it
/// opens the voice box, while recording it shows the timer and stops.
struct VoiceMarker: View {
    @ObservedObject var model: VoiceInputModel
    let activate: () -> Void
    let stop: () -> Void

    var body: some View {
        Button {
            if model.phase == .recording { stop() } else { activate() }
        } label: {
            content
                .padding(.horizontal, model.phase == .idle ? 0 : 9)
                .frame(height: 28)
                .frame(minWidth: 28)
                .background(background)
                .clipShape(Capsule())
                .overlay {
                    Capsule()
                        .strokeBorder(border, lineWidth: 0.75)
                }
                .shadow(color: .black.opacity(0.18), radius: 4, y: 1)
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel("Voice input")
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .idle:
            Image(systemName: "mic")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
        case .recording:
            TimelineView(.periodic(from: .now, by: 1.0 / 20.0)) { context in
                let time = context.date.timeIntervalSinceReferenceDate
                HStack(spacing: 6) {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 11, weight: .semibold))
                    HStack(alignment: .center, spacing: 2) {
                        ForEach(0..<5, id: \.self) { index in
                            Capsule()
                                .fill(Color.white.opacity(0.92))
                                .frame(width: 2.5, height: barHeight(index, time: time))
                        }
                    }
                    .frame(height: 16)
                    Text(elapsed)
                        .font(.system(size: 11, weight: .semibold))
                        .monospacedDigit()
                }
                .foregroundStyle(.white)
            }
        case .transcribing:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.7)
                Text("Transcribing…")
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(.secondary)
        }
    }

    private var background: some ShapeStyle {
        switch model.phase {
        case .recording: return AnyShapeStyle(Color.red)
        case .idle, .transcribing: return AnyShapeStyle(.ultraThinMaterial)
        }
    }

    /// A bar's height follows the microphone level, with a per-bar ripple so
    /// silence still reads as a live recorder.
    private func barHeight(_ index: Int, time: TimeInterval) -> CGFloat {
        let ripple = 0.5 + 0.5 * sin(time * 8 + Double(index) * 1.15)
        let level = CGFloat(max(0, min(1, model.level)))
        let shaped = level > 0.04 ? level : 0.05
        return 3 + 13 * shaped * (0.35 + 0.65 * CGFloat(ripple))
    }

    private var border: Color {
        switch model.phase {
        case .recording: return Color.red.opacity(0.9)
        case .idle, .transcribing: return Color.primary.opacity(0.12)
        }
    }

    private var help: String {
        switch model.phase {
        case .recording: return "Recording — click to stop and transcribe (⌃⌘M)"
        case .transcribing: return "Transcribing…"
        case .idle: return "Voice input (⌃⌘M)"
        }
    }

    private var elapsed: String {
        let seconds = Int(Date().timeIntervalSince(model.recordingStartedAt ?? Date()))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}


/// The floating voice HUD above the mark: recording state on top, the live
/// transcript below. It grows with the text up to a comfortable height and
/// then pins the newest line to the bottom, fading the older lines at the top.
struct VoiceTranscriptPreview: View {
    @ObservedObject var model: VoiceInputModel

    private let cardWidth: CGFloat = 420
    private let inset: CGFloat = 14
    private let maxTextHeight: CGFloat = 320

    private var text: String {
        model.partial.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Height the wrapped transcript needs at the card's text width.
    private var measuredHeight: CGFloat {
        guard !text.isEmpty else { return 18 }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 2
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13),
            .paragraphStyle: paragraph,
        ]
        let rect = NSAttributedString(string: text, attributes: attributes)
            .boundingRect(with: NSSize(width: cardWidth - inset * 2,
                                       height: .greatestFiniteMagnitude),
                          options: [.usesLineFragmentOrigin, .usesFontLeading])
        return ceil(rect.height)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            header
            Rectangle()
                .fill(Color.primary.opacity(0.08))
                .frame(height: 1)
            transcript
        }
        .padding(inset)
        .frame(width: cardWidth, alignment: .leading)
        .background {
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(.ultraThinMaterial)
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(LinearGradient(
                        colors: [Color.accentColor.opacity(0.10), Color.clear],
                        startPoint: .topLeading, endPoint: .bottomTrailing))
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
        }
        .shadow(color: .black.opacity(0.22), radius: 14, y: 5)
    }

    private var header: some View {
        HStack(spacing: 8) {
            if model.phase == .transcribing {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.75)
                Text("Transcribing…")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
            } else {
                TimelineView(.periodic(from: .now, by: 1.0 / 20.0)) { context in
                    let time = context.date.timeIntervalSinceReferenceDate
                    let pulse = 0.55 + 0.45 * sin(time * 5)
                    HStack(spacing: 8) {
                        Circle()
                            .fill(Color.red)
                            .frame(width: 8, height: 8)
                            .opacity(pulse)
                        HStack(alignment: .center, spacing: 2) {
                            ForEach(0..<4, id: \.self) { index in
                                Capsule()
                                    .fill(Color.accentColor.opacity(0.85))
                                    .frame(width: 2.5, height: headerBarHeight(index, time: time))
                            }
                        }
                        .frame(height: 14)
                    }
                }
                Text("Listening")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if let started = model.recordingStartedAt, model.phase == .recording {
                TimelineView(.periodic(from: .now, by: 0.5)) { context in
                    Text(duration(since: started, at: context.date))
                        .font(.system(size: 11, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private var transcript: some View {
        if text.isEmpty {
            Text(model.phase == .transcribing ? "Finishing…" : "Speak now…")
                .font(.system(size: 13))
                .italic()
                .foregroundStyle(.secondary)
                .frame(height: 18, alignment: .leading)
        } else if measuredHeight <= maxTextHeight {
            Text(text)
                .font(.system(size: 13))
                .lineSpacing(2)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    Text(text)
                        .font(.system(size: 13))
                        .lineSpacing(2)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                        .id("voice-tail")
                }
                .frame(height: maxTextHeight)
                .mask {
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0),
                            .init(color: .black, location: 0.16),
                            .init(color: .black, location: 1),
                        ],
                        startPoint: .top, endPoint: .bottom)
                }
                .onAppear {
                    DispatchQueue.main.async { proxy.scrollTo("voice-tail", anchor: .bottom) }
                }
                .onChange(of: text) { _, _ in
                    DispatchQueue.main.async { proxy.scrollTo("voice-tail", anchor: .bottom) }
                }
            }
        }
    }

    private func headerBarHeight(_ index: Int, time: TimeInterval) -> CGFloat {
        let ripple = 0.5 + 0.5 * sin(time * 8 + Double(index) * 1.15)
        let level = CGFloat(max(0, min(1, model.level)))
        let shaped = level > 0.04 ? level : 0.05
        return 3 + 11 * shaped * (0.35 + 0.65 * CGFloat(ripple))
    }

    private func duration(since start: Date, at now: Date) -> String {
        let seconds = Int(max(0, now.timeIntervalSince(start)))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}
