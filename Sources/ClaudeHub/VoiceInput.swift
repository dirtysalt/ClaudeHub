import AVFoundation
import Foundation
import Speech
import SwiftUI

/// Records the microphone and turns speech into text with Apple's native
/// speech recognizer: words appear while speaking and the final transcript is
/// ready almost as soon as recording stops.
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
    /// Words recognized so far, while recording and waiting for the final.
    @Published private(set) var partial = ""

    private var engine: AVAudioEngine?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var tapInstalled = false
    private var finishTimer: Timer?
    /// Bumped whenever a recognition session ends or is cancelled, so late
    /// callbacks from an old session are ignored.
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

    func startRecording() {
        guard phase == .idle else { return }
        error = nil
        requestSpeechPermission { [weak self] allowed in
            guard let self else { return }
            guard allowed else {
                self.error = "Speech recognition is off. Allow ClaudeHub in System Settings → Privacy & Security → Speech Recognition."
                return
            }
            self.requestMicrophonePermission { [weak self] micAllowed in
                guard let self else { return }
                guard micAllowed else {
                    self.error = "Microphone access is off. Allow ClaudeHub in System Settings → Privacy & Security → Microphone."
                    return
                }
                self.beginRecording()
            }
        }
    }

    private func requestSpeechPermission(_ done: @escaping (Bool) -> Void) {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized:
            done(true)
        case .notDetermined:
            SFSpeechRecognizer.requestAuthorization { status in
                DispatchQueue.main.async { done(status == .authorized) }
            }
        default:
            done(false)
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

    private func beginRecording() {
        let locale = Locale(identifier: "zh-CN")
        guard let recognizer = SFSpeechRecognizer(locale: locale) ?? SFSpeechRecognizer() else {
            error = "Speech recognition is not available on this Mac."
            return
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        if #available(macOS 13.0, *) {
            request.addsPunctuation = true
        }

        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            error = "No microphone input was found."
            return
        }

        latestText = ""
        partial = ""
        level = 0
        generation += 1
        let token = generation

        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            request.append(buffer)
            guard let channel = buffer.floatChannelData?[0] else { return }
            let frames = Int(buffer.frameLength)
            guard frames > 0 else { return }
            var sum: Float = 0
            for index in 0..<frames {
                let sample = channel[index]
                sum += sample * sample
            }
            let rms = sqrt(sum / Float(frames))
            DispatchQueue.main.async {
                self?.noteMeter(rms)
            }
        }
        tapInstalled = true

        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let failed = error != nil
            let message = error?.localizedDescription
            DispatchQueue.main.async {
                guard let self, self.generation == token else { return }
                if let text, !text.isEmpty {
                    self.latestText = text
                    self.partial = text
                }
                if isFinal {
                    self.complete(with: self.latestText)
                } else if failed {
                    if self.phase == .transcribing {
                        self.complete(with: self.latestText)
                    } else if self.latestText.isEmpty {
                        self.generation += 1
                        self.teardownAudio(cancelTask: true)
                        self.phase = .idle
                        self.error = "Speech recognition failed: \(message ?? "unknown error")"
                    }
                }
            }
        }

        do {
            engine.prepare()
            try engine.start()
        } catch {
            self.generation += 1
            teardownAudio(cancelTask: true)
            self.error = "Could not start recording: \(error.localizedDescription)"
            return
        }

        self.engine = engine
        self.request = request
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
        if tapInstalled, let engine {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        engine?.stop()
        engine = nil
        request?.endAudio()

        // The final result normally lands right away; if it does not, use the
        // last partial instead of making the user wait.
        let fallback = latestText
        let token = generation
        finishTimer?.invalidate()
        let timer = Timer(timeInterval: 0.6, repeats: false) { [weak self] _ in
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
        teardownAudio(cancelTask: true)
        phase = .idle
        error = nil
    }

    /// Ends the session and hands `text` to the terminal.
    private func complete(with text: String) {
        generation += 1
        teardownAudio(cancelTask: true)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        phase = .idle
        guard !trimmed.isEmpty else { return }
        draft = trimmed
        completedTranscriptions += 1
    }

    private func teardownAudio(cancelTask: Bool) {
        finishTimer?.invalidate()
        finishTimer = nil
        if tapInstalled, let engine {
            engine.inputNode.removeTap(onBus: 0)
        }
        tapInstalled = false
        engine?.stop()
        engine = nil
        if cancelTask { task?.cancel() }
        task = nil
        request = nil
        recordingStartedAt = nil
        level = 0
        partial = ""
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


/// Live words while speaking, floating above the voice mark.
struct VoiceTranscriptPreview: View {
    let text: String
    let transcribing: Bool

    var body: some View {
        Text(transcribing ? text : text + " …")
            .font(.system(size: 12))
            .foregroundStyle(.primary)
            .lineLimit(4)
            .frame(maxWidth: 340, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(.ultraThinMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
            }
            .shadow(color: .black.opacity(0.16), radius: 4, y: 1)
    }
}
