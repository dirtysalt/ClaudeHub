import AVFoundation
import AppKit
import Foundation
import Speech
import SwiftUI

/// Writes 24 kHz mono 16-bit PCM to a temporary WAV file while recording, so
/// even long dictation stays out of memory and can be sent as one file.
final class AudioFileWriter {
    private let queue = DispatchQueue(label: "be.optimize.claudehub.voice.file")
    private var handle: FileHandle?
    private var url: URL?
    private var bytes = 0

    init?() {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("claudehub-voice-\(UUID().uuidString).wav")
        guard FileManager.default.createFile(atPath: fileURL.path, contents: nil),
              let fileHandle = try? FileHandle(forWritingTo: fileURL) else { return nil }
        try? fileHandle.write(contentsOf: Self.wavHeader(dataBytes: 0))
        self.url = fileURL
        self.handle = fileHandle
    }

    func append(_ data: Data) {
        queue.async { [weak self] in
            guard let self, let handle = self.handle else { return }
            try? handle.write(contentsOf: data)
            self.bytes += data.count
        }
    }

    /// Closes the file and patches the WAV header with its final size.
    func finish() -> URL? {
        queue.sync {
            guard let handle = self.handle, let url = self.url else { return nil }
            self.handle = nil
            self.url = nil
            try? handle.seek(toOffset: 0)
            try? handle.write(contentsOf: Self.wavHeader(dataBytes: self.bytes))
            try? handle.close()
            return url
        }
    }

    func cancel() {
        queue.sync {
            try? self.handle?.close()
            self.handle = nil
            if let url = self.url { try? FileManager.default.removeItem(at: url) }
            self.url = nil
        }
    }

    static func wavHeader(dataBytes: Int) -> Data {
        var header = Data(capacity: 44)
        func append(_ string: String) { header.append(contentsOf: Array(string.utf8)) }
        func uint32(_ value: UInt32) {
            withUnsafeBytes(of: value.littleEndian) { header.append(contentsOf: $0) }
        }
        func uint16(_ value: UInt16) {
            withUnsafeBytes(of: value.littleEndian) { header.append(contentsOf: $0) }
        }
        let dataSize = UInt32(min(dataBytes, Int(UInt32.max) - 36))
        append("RIFF")
        uint32(36 + dataSize)
        append("WAVE")
        append("fmt ")
        uint32(16)          // PCM fmt chunk size
        uint16(1)           // PCM
        uint16(1)           // mono
        uint32(24000)       // sample rate
        uint32(24000 * 2)   // byte rate
        uint16(2)           // block align
        uint16(16)          // bits per sample
        append("data")
        uint32(dataSize)
        return header
    }
}

private struct TranscriptionError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

private enum LocalOllamaVoice {
    static let asrModel = "frozenlab/qwen3-asr:1.7b"
    static let polishModel = "gemma3:4b"
}

/// Apple's on-device speech recognizer, used only for the live preview while
/// recording; the final text still comes from OpenAI's `gpt-transcribe`.
///
/// The recognizer flushes its partial result at a pause and starts the next
/// utterance from scratch, which used to wipe the earlier preview text. It
/// keeps finished utterances in `committed` and only replaces the current
/// utterance (`segment`), restarting the task after a flush so later speech
/// still previews.
final class LocalSpeechPreview {
    private let recognizer: SFSpeechRecognizer
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var stopped = false

    // Touched on the main queue only.
    private var committed = ""
    private var segment = ""
    private var restarts = 0

    var onPartial: ((String) -> Void)?

    init?() {
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
                ?? SFSpeechRecognizer() else { return nil }
        self.recognizer = recognizer
    }

    func start() {
        DispatchQueue.main.async { [weak self] in self?.startTask() }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped else { return }
        request?.append(buffer)
    }

    func stop() {
        lock.lock()
        stopped = true
        let request = self.request
        let task = self.task
        self.request = nil
        self.task = nil
        lock.unlock()
        request?.endAudio()
        task?.cancel()
    }

    private func startTask() {
        lock.lock()
        let alreadyStopped = stopped
        lock.unlock()
        guard !alreadyStopped else { return }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        if #available(macOS 13.0, *) {
            request.addsPunctuation = true
        }
        lock.lock()
        guard !stopped else {
            lock.unlock()
            return
        }
        self.request = request
        lock.unlock()

        let task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            DispatchQueue.main.async {
                self?.handle(result: result, error: error)
            }
        }
        lock.lock()
        if stopped {
            task.cancel()
        } else {
            self.task = task
        }
        lock.unlock()
    }

    private func handle(result: SFSpeechRecognitionResult?, error: Error?) {
        lock.lock()
        let isStopped = stopped
        lock.unlock()
        guard !isStopped else { return }

        let text = result?.bestTranscription.formattedString ?? ""
        if let result, result.isFinal {
            if !text.isEmpty {
                committed = merge(committed, text)
            } else if !segment.isEmpty {
                committed = merge(committed, segment)
            }
            segment = ""
            emit()
            restart()
            return
        }
        if error != nil {
            if !segment.isEmpty {
                committed = merge(committed, segment)
                segment = ""
                emit()
            }
            restart()
            return
        }
        guard !text.isEmpty else { return }
        restarts = 0
        if segment.isEmpty {
            segment = text
        } else {
            let oldNorm = normalizedScalars(segment)
            let newNorm = normalizedScalars(text)
            let common = commonPrefixCount(oldNorm, newNorm)
            let shorter = min(oldNorm.count, newNorm.count)
            let sameUtterance = shorter > 0 && common >= max(1, Int(Double(shorter) * 0.6))
            if sameUtterance {
                // A shorter prefix is a partial revision; keep the longer text.
                if newNorm.count >= oldNorm.count || !oldNorm.starts(with: newNorm) {
                    segment = text
                }
            } else {
                committed = merge(committed, segment)
                segment = text
            }
        }
        emit()
    }

    private func restart() {
        // Avoid a tight retry loop if the recognizer is unavailable.
        guard restarts < 30 else { return }
        restarts += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.startTask()
        }
    }

    private func emit() {
        let text = merge(committed, segment)
        if !text.isEmpty { onPartial?(text) }
    }

    /// Normalizes text for overlap checks: letters and digits only, lowercased,
    /// so punctuation or spacing differences between passes do not hide a
    /// repeated phrase.
    private func normalizedScalars(_ string: String) -> [Unicode.Scalar] {
        string.lowercased().unicodeScalars.filter {
            $0.properties.isAlphabetic || $0.properties.numericType != nil
        }
    }

    private func commonPrefixCount(_ a: [Unicode.Scalar], _ b: [Unicode.Scalar]) -> Int {
        let shorter = min(a.count, b.count)
        var count = 0
        while count < shorter, a[count] == b[count] { count += 1 }
        return count
    }

    /// Joins two segments, dropping a repeated phrase where the end of the
    /// first overlaps the start of the second (a pause split mid-sentence can
    /// make the recognizer repeat the last few words). Works on letters and
    /// digits so punctuation differences do not defeat the match.
    private func merge(_ first: String, _ second: String) -> String {
        guard !first.isEmpty else { return second }
        guard !second.isEmpty else { return first }
        let a = normalizedScalars(first)
        let b = normalizedScalars(second)
        let limit = min(160, a.count, b.count)
        if limit > 0 {
            for length in stride(from: limit, through: 1, by: -1) {
                let start = a.count - length
                var matches = true
                for offset in 0..<length where a[start + offset] != b[offset] {
                    matches = false
                    break
                }
                if matches {
                    var rest = dropPrefix(of: second, normalizedCount: length)
                    if let last = first.last, last.isPunctuation || last.isWhitespace {
                        while let head = rest.first, head.isPunctuation || head.isWhitespace {
                            rest.removeFirst()
                        }
                    }
                    return join(first, rest)
                }
            }
        }
        return join(first, second)
    }

    /// Drops the leading characters of `string` that make up the first
    /// `normalizedCount` normalized scalars.
    private func dropPrefix(of string: String, normalizedCount: Int) -> String {
        guard normalizedCount > 0 else { return string }
        var count = 0
        var index = string.startIndex
        while index < string.endIndex, count < normalizedCount {
            let character = string[index]
            count += normalizedScalars(String(character)).count
            index = string.index(after: index)
        }
        return String(string[index...])
    }

    private func join(_ first: String, _ second: String) -> String {
        guard !first.isEmpty else { return second }
        guard !second.isEmpty else { return first }
        if let last = first.unicodeScalars.last, let head = second.unicodeScalars.first,
           !last.properties.isWhitespace, !head.properties.isWhitespace,
           last.isASCII, head.isASCII {
            return first + " " + second
        }
        return first + second
    }
}

/// Lets the audio tap hand buffers to a preview that may be created a moment
/// later, once the speech permission callback arrives.
final class SpeechPreviewBox {
    private let lock = NSLock()
    private var preview: LocalSpeechPreview?

    func set(_ preview: LocalSpeechPreview?) {
        lock.lock()
        self.preview = preview
        lock.unlock()
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let current = preview
        lock.unlock()
        current?.append(buffer)
    }

    func stop() {
        lock.lock()
        let current = preview
        preview = nil
        lock.unlock()
        current?.stop()
    }
}

/// Records the microphone locally and, once recording stops, transcribes the
/// whole take with OpenAI's accuracy-focused `gpt-transcribe` model.
enum VoiceLiveProvider: String, CaseIterable, Identifiable {
    case local
    case openAIRealtime

    var id: String { rawValue }

    var title: String {
        switch self {
        case .local: return "Local (macOS)"
        case .openAIRealtime: return "OpenAI Realtime (gpt-realtime-whisper)"
        }
    }
}

enum VoiceFinalTranscribeProvider: String, CaseIterable, Identifiable {
    case none
    case openAI
    case deepSeek
    case ollama

    var id: String { rawValue }

    var title: String {
        switch self {
        case .none: return "None"
        case .openAI: return "OpenAI (gpt-transcribe)"
        case .deepSeek: return "DeepSeek ASR"
        case .ollama: return "Local Qwen3-ASR (Ollama)"
        }
    }
}

enum VoiceLocalPolishProvider: String, CaseIterable, Identifiable {
    case none
    case gemma3

    var id: String { rawValue }

    var title: String {
        switch self {
        case .none: return "None"
        case .gemma3: return "gemma3:4b"
        }
    }

    /// Ollama model for the polish pass, nil when disabled.
    var model: String? {
        switch self {
        case .none: return nil
        case .gemma3: return "gemma3:4b"
        }
    }
}

enum VoiceDictationSettings {
    static let liveProviderKey = "voiceLiveProvider"
    static let finalProviderKey = "voiceFinalTranscribeProvider"
    static let localPolishModelKey = "voiceLocalPolishModel"

    static var liveProvider: VoiceLiveProvider {
        get { VoiceLiveProvider(rawValue: UserDefaults.standard.string(forKey: liveProviderKey) ?? "") ?? .local }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: liveProviderKey) }
    }

    static var finalProvider: VoiceFinalTranscribeProvider {
        get {
            VoiceFinalTranscribeProvider(rawValue: UserDefaults.standard.string(forKey: finalProviderKey) ?? "") ?? .openAI
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: finalProviderKey) }
    }

    static var localPolishModel: VoiceLocalPolishProvider {
        get {
            if let raw = UserDefaults.standard.string(forKey: localPolishModelKey),
               let value = VoiceLocalPolishProvider(rawValue: raw) { return value }
            // Migrate the old boolean toggle.
            if UserDefaults.standard.bool(forKey: "voiceLocalPolish") { return .gemma3 }
            return .none
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: localPolishModelKey) }
    }
}

/// Streams microphone audio to OpenAI's Realtime transcription session
/// (`gpt-realtime-whisper`) so words show up while speaking.
final class OpenAIRealtimePreview {
    private let queue = DispatchQueue(label: "be.optimize.claudehub.voice.realtime")
    private let urlSession: URLSession
    private let task: URLSessionWebSocketTask
    private var ready = false
    private var closed = false
    private var sending = false
    private var outbox: [String] = []
    private var deltaText = ""

    var onDelta: ((String) -> Void)?
    var onFinal: ((String) -> Void)?
    var onError: ((String) -> Void)?

    init(key: String) {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 30
        urlSession = URLSession(configuration: configuration)
        var request = URLRequest(url: URL(string: "wss://api.openai.com/v1/realtime?intent=transcription")!)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        task = urlSession.webSocketTask(with: request)
    }

    func start() {
        task.resume()
        queue.async { [weak self] in
            guard let self else { return }
            let update: [String: Any] = [
                "type": "session.update",
                "session": [
                    "type": "transcription",
                    "audio": [
                        "input": [
                            "format": ["type": "audio/pcm", "rate": 24000],
                            "transcription": ["model": "gpt-realtime-whisper", "delay": "low"],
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
            DispatchQueue.main.async { [weak self] in self?.onFinal?(transcript) }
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

/// Records the microphone locally and optionally transcribes the whole take
/// with OpenAI's accuracy-focused `gpt-transcribe` model.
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
    /// A soft message, e.g. the final gpt-transcribe pass failed and the live
    /// text was kept instead.
    @Published var notice: String?
    @Published private(set) var recordingStartedAt: Date?
    /// Counts successful transcriptions, so the input is inserted once.
    @Published private(set) var completedTranscriptions = 0
    /// Current microphone loudness, 0...1, for the recording waveform.
    @Published private(set) var level: Double = 0
    /// Live words while speaking.
    @Published private(set) var partial = ""
    /// True while the transcription will be delivered to another app, so the
    /// in-terminal card stays out of the way of the global panel.
    @Published var deliversExternally = false

    /// Called once a recording completes with the final text (possibly empty).
    var onCompletedText: ((String) -> Void)?
    /// Called when live realtime text is ready before the optional final pass.
    var onProvisionalText: ((String) -> Void)?
    /// Called when recording fails, with a message for the user.
    var onErrorText: ((String) -> Void)?
    /// Called when the final pass failed but live text was kept.
    var onNoticeText: ((String) -> Void)?

    private var engine: AVAudioEngine?
    private var converter: AVAudioConverter?
    private var tapInstalled = false
    private var writer: AudioFileWriter?
    private var previewBox: SpeechPreviewBox?
    private var realtimeSession: OpenAIRealtimePreview?
    private var apiKey: String?
    private var deepSeekKey: String?
    private var keysResolved = false
    private var resolvingKey = false
    private var finishTimer: Timer?
    private var liveFinalTimer: Timer?
    private var transcribeTask: Task<Void, Never>?
    /// Bumped whenever a recording ends or is cancelled, so late results from
    /// an older take are ignored.
    private var generation = 0

    private var activeProvider: VoiceLiveProvider = .local
    private var activeFinalProvider: VoiceFinalTranscribeProvider = .openAI
    private var activeUseFinalTranscribe = false
    private var latestStreamingText = ""
    private var liveFinalText: String?
    private var provisionalDelivered = false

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

    /// Reads the API keys ahead of time so the first take does not wait on them.
    func warmUp() {
        guard !keysResolved, !resolvingKey else { return }
        resolvingKey = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let keys = Self.readAPIKeys()
            DispatchQueue.main.async {
                guard let self else { return }
                self.resolvingKey = false
                self.keysResolved = true
                self.apiKey = keys.openAI
                self.deepSeekKey = keys.deepSeek
            }
        }
    }

    func startRecording() {
        guard phase == .idle else { return }
        error = nil
        notice = nil
        let provider = VoiceDictationSettings.liveProvider
        let finalProvider = VoiceDictationSettings.finalProvider
        let useFinal = finalProvider != .none
        requestMicrophonePermission { [weak self] granted in
            guard let self else { return }
            guard granted else {
                self.error = "Microphone access is off. Allow ClaudeHub in System Settings → Privacy & Security → Microphone."
                return
            }
            self.prepareKeys(provider: provider, useFinal: useFinal, finalProvider: finalProvider)
        }
    }

    private func prepareKeys(provider: VoiceLiveProvider, useFinal: Bool,
                             finalProvider: VoiceFinalTranscribeProvider) {
        let needsOpenAI = provider == .openAIRealtime || (useFinal && finalProvider == .openAI)
        let needsDeepSeek = useFinal && finalProvider == .deepSeek
        let missingOpenAI = needsOpenAI && apiKey == nil
        let missingDeepSeek = needsDeepSeek && deepSeekKey == nil
        if !missingOpenAI && !missingDeepSeek {
            startAudio(provider: provider, useFinal: useFinal, finalProvider: finalProvider)
            return
        }
        let name = missingDeepSeek ? "DEEPSEEK_API_KEY" : "OPENAI_API_KEY"
        if keysResolved {
            error = "No \(name) found in the environment or ~/.private/files/dev.rc."
            return
        }
        resolvingKey = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let keys = Self.readAPIKeys()
            DispatchQueue.main.async {
                guard let self else { return }
                self.resolvingKey = false
                self.keysResolved = true
                self.apiKey = keys.openAI
                self.deepSeekKey = keys.deepSeek
                self.prepareKeys(provider: provider, useFinal: useFinal, finalProvider: finalProvider)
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

    private func startAudio(provider: VoiceLiveProvider, useFinal: Bool,
                            finalProvider: VoiceFinalTranscribeProvider) {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            error = "No microphone input was found."
            return
        }
        guard let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24000,
                                         channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: inputFormat, to: target),
              let writer = AudioFileWriter() else {
            error = "Could not prepare audio for transcription."
            return
        }

        generation += 1
        let token = generation
        partial = ""
        latestStreamingText = ""
        liveFinalText = nil
        provisionalDelivered = false
        level = 0
        activeProvider = provider
        activeFinalProvider = finalProvider
        activeUseFinalTranscribe = useFinal
        self.writer = writer

        var realtime: OpenAIRealtimePreview?
        if provider == .openAIRealtime {
            guard let key = apiKey else {
                writer.cancel()
                self.writer = nil
                error = "No OPENAI_API_KEY found in the environment or ~/.private/files/dev.rc."
                return
            }
            let session = OpenAIRealtimePreview(key: key)
            session.onDelta = { [weak self] text in
                guard let self, self.generation == token, self.phase != .idle else { return }
                self.latestStreamingText = text
                self.partial = text
            }
            session.onFinal = { [weak self] text in
                guard let self, self.generation == token else { return }
                self.handleRealtimeFinal(text)
            }
            session.onError = { [weak self] message in
                guard let self, self.generation == token else { return }
                self.handleRealtimeError(message)
            }
            session.start()
            self.realtimeSession = session
            realtime = session
        } else {
            self.realtimeSession = nil
        }

        let previewBox = SpeechPreviewBox()
        self.previewBox = previewBox

        let ratio = target.sampleRate / inputFormat.sampleRate
        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] buffer, _ in
            if provider == .local { previewBox.append(buffer) }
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
                    writer.append(data)
                    realtime?.append(audioBase64: data.base64EncodedString())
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
            writer.cancel()
            self.writer = nil
            realtimeSession?.close()
            realtimeSession = nil
            failRecording("Could not start recording: \(error.localizedDescription)")
            return
        }

        self.engine = engine
        self.converter = converter
        recordingStartedAt = Date()
        phase = .recording
        if provider == .local {
            startSpeechPreview(for: token, box: previewBox)
        }
    }

    /// Best-effort live words from the on-device recognizer; if speech access
    /// is off the recording and the final gpt-transcribe result still work.
    private func startSpeechPreview(for token: Int, box: SpeechPreviewBox) {
        let begin: () -> Void = { [weak self] in
            guard let self, self.generation == token, self.phase == .recording,
                  let preview = LocalSpeechPreview() else { return }
            preview.onPartial = { [weak self] text in
                guard let self, self.generation == token, self.phase != .idle else { return }
                self.latestStreamingText = text
                self.partial = text
            }
            preview.start()
            box.set(preview)
        }
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized:
            begin()
        case .notDetermined:
            SFSpeechRecognizer.requestAuthorization { status in
                DispatchQueue.main.async {
                    if status == .authorized { begin() }
                }
            }
        default:
            break
        }
    }

    private func noteMeter(_ rms: Float) {
        // Speech sits around 0.02...0.2 RMS; scale that to 0...1 and smooth a
        // little so the bars move naturally.
        let target = Double(max(0, min(1, rms * 10)))
        level = level * 0.6 + target * 0.4
    }

    private func handleRealtimeFinal(_ text: String) {
        guard phase != .idle else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = liveFallbackText()
        let final = trimmed.isEmpty ? fallback : trimmed
        guard !final.isEmpty else { return }
        liveFinalText = final
        latestStreamingText = final
        if phase == .transcribing {
            if !activeUseFinalTranscribe {
                complete(with: final)
            } else if activeProvider == .openAIRealtime {
                deliverProvisional(final)
            }
        }
    }

    private func handleRealtimeError(_ message: String) {
        guard phase != .idle else { return }
        if phase == .transcribing {
            if !activeUseFinalTranscribe {
                let text = liveFallbackText()
                if !text.isEmpty { complete(with: text) } else { failRecording(message) }
            } else if activeProvider == .openAIRealtime {
                deliverProvisional(liveFallbackText())
            }
        }
    }

    private func deliverProvisional(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !provisionalDelivered, !trimmed.isEmpty else { return }
        provisionalDelivered = true
        onProvisionalText?(trimmed)
    }

    private func liveFallbackText() -> String {
        let final = (liveFinalText ?? latestStreamingText).trimmingCharacters(in: .whitespacesAndNewlines)
        if !final.isEmpty { return final }
        return partial.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func stopAndTranscribe() {
        guard phase == .recording, let writer = self.writer else { return }
        let duration = recordingStartedAt.map { Date().timeIntervalSince($0) } ?? 0
        let provider = activeProvider
        let useFinal = activeUseFinalTranscribe
        let finalProvider = activeFinalProvider
        self.writer = nil
        phase = .transcribing
        teardownAudio()
        if provider == .openAIRealtime { realtimeSession?.commit() }

        let url = writer.finish()

        if !useFinal {
            switch provider {
            case .local:
                complete(with: liveFallbackText())
            case .openAIRealtime:
                startLiveFinalTimer(seconds: 3.0)
            }
            return
        }

        // A realtime session delivers its own full sentence quickly; it goes
        // in first as a provisional result while gpt-transcribe runs.
        if provider == .openAIRealtime {
            startProvisionalTimer(seconds: 1.5)
        }

        let token = generation
        guard let url else {
            finishWithLiveFallback(failure: "Could not finish the recording.")
            return
        }
        let key: String?
        let keyName: String
        let providerName: String
        switch finalProvider {
        case .none:
            key = nil
            keyName = ""
            providerName = "None"
        case .openAI:
            key = apiKey
            keyName = "OPENAI_API_KEY"
            providerName = "gpt-transcribe"
        case .deepSeek:
            key = deepSeekKey
            keyName = "DEEPSEEK_API_KEY"
            providerName = "DeepSeek ASR"
        case .ollama:
            key = nil
            keyName = ""
            providerName = "Qwen3-ASR (Ollama)"
        }
        if finalProvider != .ollama, finalProvider != .none, key == nil {
            try? FileManager.default.removeItem(at: url)
            finishWithLiveFallback(failure: "No \(keyName) found in the environment or ~/.private/files/dev.rc.")
            return
        }
        let polishModel = VoiceDictationSettings.localPolishModel.model

        let baseTimeout: TimeInterval
        switch finalProvider {
        case .ollama:
            baseTimeout = max(30, min(300, 20 + duration * 0.8))
        default:
            baseTimeout = max(10, min(30, 6 + duration * 0.2))
        }
        let timeout = baseTimeout + (polishModel != nil ? 15 : 0)
        finishTimer?.invalidate()
        let timer = Timer(timeInterval: timeout, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.generation == token, self.phase == .transcribing else { return }
                self.finishWithLiveFallback(failure: "\(providerName) timed out.")
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        finishTimer = timer

        transcribeTask?.cancel()
        transcribeTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                var text: String
                switch finalProvider {
                case .none:
                    text = ""
                case .openAI:
                    text = try await Self.transcribe(fileAt: url, key: key!)
                case .deepSeek:
                    text = try await Self.transcribeDeepSeek(fileAt: url, key: key!)
                case .ollama:
                    text = try await Self.transcribeOllama(fileAt: url)
                }
                if let polishModel, !text.isEmpty {
                    text = await Self.polishText(text, model: polishModel)
                }
                try? FileManager.default.removeItem(at: url)
                await MainActor.run {
                    guard let self, self.generation == token else { return }
                    self.complete(with: text)
                }
            } catch {
                try? FileManager.default.removeItem(at: url)
                await MainActor.run {
                    guard let self, self.generation == token else { return }
                    let message = (error as? TranscriptionError)?.message ?? error.localizedDescription
                    self.finishWithLiveFallback(failure: message)
                }
            }
        }
    }

    private func startLiveFinalTimer(seconds: TimeInterval) {
        liveFinalTimer?.invalidate()
        let token = generation
        let timer = Timer(timeInterval: seconds, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.generation == token, self.phase == .transcribing else { return }
                self.complete(with: self.liveFallbackText())
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        liveFinalTimer = timer
    }

    private func startProvisionalTimer(seconds: TimeInterval) {
        liveFinalTimer?.invalidate()
        let token = generation
        let timer = Timer(timeInterval: seconds, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.generation == token, self.phase == .transcribing else { return }
                self.deliverProvisional(self.liveFallbackText())
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        liveFinalTimer = timer
    }

    /// The final pass failed or timed out: keep whatever live text we have,
    /// and say so when that text came from the realtime stream.
    private func finishWithLiveFallback(failure: String) {
        let live = liveFallbackText()
        if activeProvider == .openAIRealtime {
            deliverProvisional(live)
        }
        if !live.isEmpty {
            let message = "\(failure) Kept the live transcription instead."
            notice = message
            onNoticeText?(message)
            complete(with: live)
        } else {
            failRecording(failure)
        }
    }

    /// Stops everything without inserting anything.
    func cancel() {
        generation += 1
        stopTranscriptionWork()
        teardownAudio()
        writer?.cancel()
        writer = nil
        phase = .idle
        error = nil
        notice = nil
        partial = ""
    }

    private func complete(with text: String) {
        generation += 1
        stopTranscriptionWork()
        teardownAudio()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        phase = .idle
        partial = ""
        if !trimmed.isEmpty {
            draft = trimmed
            completedTranscriptions += 1
        }
        onCompletedText?(trimmed)
    }

    private func failRecording(_ message: String) {
        generation += 1
        stopTranscriptionWork()
        teardownAudio()
        phase = .idle
        error = message
        partial = ""
        onErrorText?(message)
    }

    private func stopTranscriptionWork() {
        finishTimer?.invalidate()
        finishTimer = nil
        liveFinalTimer?.invalidate()
        liveFinalTimer = nil
        transcribeTask?.cancel()
        transcribeTask = nil
        realtimeSession?.close()
        realtimeSession = nil
    }

    private func teardownAudio() {
        if tapInstalled, let engine {
            engine.inputNode.removeTap(onBus: 0)
        }
        tapInstalled = false
        engine?.stop()
        engine = nil
        converter = nil
        previewBox?.stop()
        previewBox = nil
        recordingStartedAt = nil
        level = 0
    }

    nonisolated private static func readAPIKeys() -> (openAI: String?, deepSeek: String?) {
        var openAI = ProcessInfo.processInfo.environment["OPENAI_API_KEY"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var deepSeek = ProcessInfo.processInfo.environment["DEEPSEEK_API_KEY"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if openAI?.isEmpty == true { openAI = nil }
        if deepSeek?.isEmpty == true { deepSeek = nil }
        if openAI != nil && deepSeek != nil { return (openAI, deepSeek) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lc", "source \"$HOME/.shrc\" >/dev/null 2>&1; printf '%s\\n%s' \"$OPENAI_API_KEY\" \"$DEEPSEEK_API_KEY\""]
        process.standardError = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        do { try process.run() } catch { return (openAI, deepSeek) }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let output = String(data: data, encoding: .utf8) else { return (openAI, deepSeek) }
        let parts = output.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        if openAI == nil, parts.count > 0, !parts[0].isEmpty { openAI = parts[0] }
        if deepSeek == nil, parts.count > 1, !parts[1].isEmpty { deepSeek = parts[1] }
        return (openAI, deepSeek)
    }

    // MARK: - gpt-transcribe

    nonisolated private static func transcribe(fileAt url: URL, key: String) async throws -> String {
        let boundary = "----ClaudeHubVoice\(UUID().uuidString)"
        var body = Data()
        func field(_ string: String) { body.append(Data(string.utf8)) }
        field("--\(boundary)\r\n")
        field("Content-Disposition: form-data; name=\"model\"\r\n\r\ngpt-transcribe\r\n")
        field("--\(boundary)\r\n")
        field("Content-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\n")
        field("Content-Type: audio/wav\r\n\r\n")
        body.append(try Data(contentsOf: url))
        field("\r\n--\(boundary)--\r\n")

        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 300
        configuration.timeoutIntervalForResource = 600
        configuration.waitsForConnectivity = true
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }

        var lastError: Error?
        for attempt in 1...3 {
            var request = URLRequest(url: URL(string: "https://api.openai.com/v1/audio/transcriptions")!)
            request.httpMethod = "POST"
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
            request.timeoutInterval = 300
            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw TranscriptionError("Transcription failed: no response from OpenAI.")
                }
                if http.statusCode == 200 {
                    struct Response: Decodable { let text: String }
                    return try JSONDecoder().decode(Response.self, from: data).text
                }
                var detail = String(data: data, encoding: .utf8) ?? ""
                if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let error = object["error"] as? [String: Any],
                   let message = error["message"] as? String {
                    detail = message
                }
                let message = "gpt-transcribe failed (\(http.statusCode)): \(detail.prefix(200))"
                if (500...599).contains(http.statusCode), attempt < 3 {
                    lastError = TranscriptionError(message)
                    try? await Task.sleep(nanoseconds: UInt64(attempt) * 600_000_000)
                    continue
                }
                throw TranscriptionError(message)
            } catch let error as TranscriptionError {
                throw error
            } catch {
                lastError = error
                if attempt < 3 {
                    try? await Task.sleep(nanoseconds: UInt64(attempt) * 600_000_000)
                    continue
                }
                throw TranscriptionError("Network error talking to OpenAI: \(error.localizedDescription). Please try again.")
            }
        }
        throw TranscriptionError(lastError?.localizedDescription ?? "Transcription failed.")
    }

    // MARK: - DeepSeek ASR

    nonisolated private static func transcribeDeepSeek(fileAt url: URL, key: String) async throws -> String {
        let data = try Data(contentsOf: url)
        guard data.count > 44 else { throw TranscriptionError("The recording was empty.") }
        let pcm = data.dropFirst(44)
        // DeepSeek accepts at most 120 s / 8 MiB per request; slice at 110 s.
        let maxChunk = 110 * 24000 * 2
        var chunks: [Data] = []
        if pcm.count <= maxChunk {
            chunks = [Data(data)]
        } else {
            var offset = pcm.startIndex
            while offset < pcm.endIndex {
                let end = pcm.index(offset, offsetBy: maxChunk, limitedBy: pcm.endIndex) ?? pcm.endIndex
                let part = Data(pcm[offset..<end])
                chunks.append(AudioFileWriter.wavHeader(dataBytes: part.count) + part)
                offset = end
            }
        }
        var pieces: [String] = []
        for chunk in chunks {
            let text = try await deepSeekOnce(wavData: chunk, key: key)
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { pieces.append(trimmed) }
        }
        return joinTranscriptionPieces(pieces)
    }

    nonisolated private static func joinTranscriptionPieces(_ pieces: [String]) -> String {
        var result = ""
        for piece in pieces {
            guard !result.isEmpty else { result = piece; continue }
            if let last = result.unicodeScalars.last, let head = piece.unicodeScalars.first,
               last.isASCII, head.isASCII,
               (last.properties.isAlphabetic || last.properties.numericType != nil),
               (head.properties.isAlphabetic || head.properties.numericType != nil) {
                result += " "
            }
            result += piece
        }
        return result
    }

    nonisolated private static func deepSeekOnce(wavData: Data, key: String) async throws -> String {
        let boundary = "----ClaudeHubVoice\(UUID().uuidString)"
        var body = Data()
        func field(_ string: String) { body.append(Data(string.utf8)) }
        field("--\(boundary)\r\n")
        field("Content-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\n")
        field("Content-Type: audio/wav\r\n\r\n")
        body.append(wavData)
        field("\r\n--\(boundary)--\r\n")

        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 300
        configuration.timeoutIntervalForResource = 600
        configuration.waitsForConnectivity = true
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }

        var lastError: Error?
        for attempt in 1...3 {
            var request = URLRequest(url: URL(string: "https://api.deepseek.com/v1/tools/asr")!)
            request.httpMethod = "POST"
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
            request.timeoutInterval = 300
            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw TranscriptionError("DeepSeek ASR: no response.")
                }
                if http.statusCode == 200 {
                    struct Response: Decodable { let text: String }
                    return try JSONDecoder().decode(Response.self, from: data).text
                }
                var detail = String(data: data, encoding: .utf8) ?? ""
                if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    if let error = object["error"] as? [String: Any],
                       let message = error["message"] as? String {
                        detail = message
                    } else if let message = object["message"] as? String {
                        detail = message
                    }
                }
                let message = "DeepSeek ASR failed (\(http.statusCode)): \(detail.prefix(200))"
                if [429, 500, 502, 503, 504].contains(http.statusCode), attempt < 3 {
                    lastError = TranscriptionError(message)
                    try? await Task.sleep(nanoseconds: UInt64(attempt) * 600_000_000)
                    continue
                }
                throw TranscriptionError(message)
            } catch let error as TranscriptionError {
                throw error
            } catch {
                lastError = error
                if attempt < 3 {
                    try? await Task.sleep(nanoseconds: UInt64(attempt) * 600_000_000)
                    continue
                }
                throw TranscriptionError("Network error talking to DeepSeek: \(error.localizedDescription). Please try again.")
            }
        }
        throw TranscriptionError(lastError?.localizedDescription ?? "DeepSeek ASR failed.")
    }

    // MARK: - Local Qwen3-ASR via Ollama

    nonisolated private static func transcribeOllama(fileAt url: URL) async throws -> String {
        let samples24 = try readPCM24k(from: url)
        let samples16 = resample24kTo16k(samples24)
        guard !samples16.isEmpty else { throw TranscriptionError("The recording was empty.") }
        var pieces: [String] = []
        for chunk in splitASRChunks(samples16) {
            let wav = makeWAV16k(samples: chunk)
            let raw = try await ollamaASROnce(wavData: wav)
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { pieces.append(trimmed) }
        }
        let raw = joinTranscriptionPieces(pieces)
        guard !raw.isEmpty else { throw TranscriptionError("Qwen3-ASR returned no text.") }
        return raw
    }

    /// Runs the optional local correction pass. Works for any final provider;
    /// if Ollama/the model is unavailable, or the model rewrites too much, the
    /// original transcript is kept.
    nonisolated private static func polishText(_ raw: String, model: String) async -> String {
        guard let cleaned = try? await ollamaPolish(raw, model: model) else { return raw }
        let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.count >= max(1, raw.count / 3),
              trimmed.count <= raw.count * 2 else { return raw }
        return trimmed
    }

    nonisolated private static func readPCM24k(from url: URL) throws -> [Int16] {
        let data = try Data(contentsOf: url)
        guard data.count > 44 else { throw TranscriptionError("The recording was empty.") }
        let pcm = data.subdata(in: 44..<data.count)
        let count = pcm.count / 2
        guard count > 0 else { throw TranscriptionError("The recording was empty.") }
        var samples = [Int16](repeating: 0, count: count)
        _ = samples.withUnsafeMutableBytes { pcm.copyBytes(to: $0) }
        return samples
    }

    /// Linear interpolation from the writer's 24 kHz mono 16-bit PCM to the
    /// 16 kHz mono WAV Qwen3-ASR expects.
    nonisolated private static func resample24kTo16k(_ input: [Int16]) -> [Int16] {
        guard !input.isEmpty else { return [] }
        let count = Int(Double(input.count) * 16000.0 / 24000.0)
        guard count > 0 else { return [] }
        var output = [Int16](repeating: 0, count: count)
        for i in 0..<count {
            let pos = Double(i) * 1.5
            let idx = Int(pos)
            let frac = pos - Double(idx)
            let a = Double(input[min(idx, input.count - 1)])
            let b = Double(input[min(idx + 1, input.count - 1)])
            let value = Int((a + (b - a) * frac).rounded())
            output[i] = Int16(max(Int(Int16.min), min(Int(Int16.max), value)))
        }
        return output
    }

    /// Split long recordings around pauses. Qwen3-ASR is accurate up to about
    /// a minute per request but degrades on very long clips.
    nonisolated private static func splitASRChunks(_ samples: [Int16],
                                                  sampleRate: Int = 16000) -> [[Int16]] {
        let maxSeconds = 45
        let minSeconds = 20
        let maxLen = maxSeconds * sampleRate
        guard samples.count > maxLen else { return [samples] }
        let minLen = minSeconds * sampleRate
        let window = sampleRate / 10
        var chunks: [[Int16]] = []
        var start = 0
        while start < samples.count {
            let remaining = samples.count - start
            if remaining <= maxLen { chunks.append(Array(samples[start..<samples.count])); break }
            var bestEnd = start + maxLen
            var bestEnergy = Int64.max
            var end = start + maxLen
            while end >= start + minLen {
                let from = end - window
                var sum: Int64 = 0
                var i = from
                while i < end {
                    let v = Int64(samples[i])
                    sum += v * v
                    i += 1
                }
                if sum < bestEnergy {
                    bestEnergy = sum
                    bestEnd = end
                }
                // Quiet enough to be a pause between words.
                if bestEnergy < Int64(window) * 300 * 300 { break }
                end -= window
            }
            chunks.append(Array(samples[start..<bestEnd]))
            start = bestEnd
        }
        return chunks
    }

    nonisolated private static func makeWAV16k(samples: [Int16]) -> Data {
        var data = Data(capacity: 44 + samples.count * 2)
        func append(_ string: String) { data.append(contentsOf: Array(string.utf8)) }
        func uint32(_ value: UInt32) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        func uint16(_ value: UInt16) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        let bytes = samples.count * 2
        append("RIFF")
        uint32(36 + UInt32(min(bytes, Int(UInt32.max) - 36)))
        append("WAVE")
        append("fmt ")
        uint32(16)
        uint16(1)
        uint16(1)
        uint32(16000)
        uint32(16000 * 2)
        uint16(2)
        uint16(16)
        append("data")
        uint32(UInt32(min(bytes, Int(UInt32.max) - 36)))
        samples.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }

    nonisolated private static func ollamaASROnce(wavData: Data) async throws -> String {
        let content = try await ollamaChat(model: LocalOllamaVoice.asrModel,
                                           content: "",
                                           audio: wavData,
                                           timeout: 120)
        if let range = content.range(of: "<asr_text>") {
            return String(content[range.upperBound...])
        }
        return content
    }

    nonisolated private static func ollamaPolish(_ raw: String, model: String) async throws -> String {
        let prompt = """
        You clean up speech-to-text output for a developer's terminal dictation. \
        The text may be Chinese, English, or mixed. Fix obvious ASR errors, \
        punctuation, capitalization, spacing, and misrecognized technical terms \
        when the intended term is clear from context (for example: CloudHub -> \
        ClaudeHub, Quin A S R -> Qwen ASR, Swift with -> swift build, Gemini -> \
        Gemma; useful vocabulary: Ollama, GitHub, pull request, tmux, Lark, \
        JSON). Remove filler words (嗯、啊、那个、就是说) and repeated or \
        stuttered phrases, keeping each point once. Keep all substantive points, \
        the speaker's original language, wording, and order. Do not translate, \
        summarize away content, add content, or answer the text. If a term is \
        ambiguous, leave it unchanged. Return only the cleaned text.

        Input: 嗯，那个，这个比较麻烦，这个比较麻烦，这个的确比较麻烦。
        Output: 这个比较麻烦，这个的确比较麻烦。

        Input: \(raw)
        """
        let response = try await ollamaChat(model: model,
                                            content: prompt,
                                            audio: nil,
                                            timeout: 90)
        // Some models wrap the whole answer in quotes or a code fence.
        var text = response.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```"), let range = text.range(of: "\n") {
            text = String(text[range.upperBound...])
            if text.hasSuffix("```") { text = String(text.dropLast(3)) }
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
    }

    nonisolated private static func ollamaChat(model: String, content: String,
                                              audio: Data?, timeout: TimeInterval) async throws -> String {
        var message: [String: Any] = ["role": "user", "content": content]
        if let audio { message["images"] = [audio.base64EncodedString()] }
        let payload: [String: Any] = [
            "model": model,
            "stream": false,
            "messages": [message],
            "options": ["temperature": 0],
        ]
        var request = URLRequest(url: URL(string: "http://127.0.0.1:11434/api/chat")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        request.timeoutInterval = timeout
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout + 30
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw TranscriptionError("Ollama returned no response.")
            }
            guard http.statusCode == 200 else {
                var detail = String(data: data, encoding: .utf8) ?? ""
                if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let error = object["error"] as? String {
                    detail = error
                }
                if detail.contains("not found") {
                    let pull = model == LocalOllamaVoice.asrModel ? LocalOllamaVoice.asrModel : LocalOllamaVoice.polishModel
                    detail += " (run: ollama pull \(pull))"
                }
                throw TranscriptionError("Ollama \(model) failed (\(http.statusCode)): \(detail.prefix(200))")
            }
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let message = object["message"] as? [String: Any],
                  let content = message["content"] as? String else {
                throw TranscriptionError("Ollama \(model) returned an unexpected response.")
            }
            return content
        } catch let error as TranscriptionError {
            throw error
        } catch {
            throw TranscriptionError("Ollama \(model) failed: \(error.localizedDescription). Is Ollama running?")
        }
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
