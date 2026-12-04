import AVFoundation
import Foundation
import Speech

/// On-device streaming dictation. Uses Apple's SpeechAnalyzer (macOS 26) with a fallback to
/// SFSpeechRecognizer when the locale's assets aren't available yet.
@MainActor
final class DictationEngine {
    struct Update { var finalText: String; var volatileText: String }
    var onUpdate: ((Update) -> Void)?
    private(set) var isRunning = false

    private var audioEngine: AVAudioEngine?
    private var analyzer: SpeechAnalyzer?
    private var transcriber: SpeechTranscriber?
    private var feeder: AudioFeeder?
    private var resultsTask: Task<Void, Never>?
    private var finalText = ""
    private var volatileText = ""

    // Fallback path
    private var sfRecognizer: SFSpeechRecognizer?
    private var sfRequest: SFSpeechAudioBufferRecognitionRequest?
    private var sfTask: SFSpeechRecognitionTask?
    private var sfDone = false

    static func requestMicrophoneAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    func start(locale: Locale) async throws {
        finalText = ""; volatileText = ""; sfDone = false
        let engine = AVAudioEngine()
        audioEngine = engine
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0 else { throw DictationError.noMicrophone }

        if await Self.analyzerSupports(locale) {
            try await startAnalyzer(locale: locale, input: input, inputFormat: inputFormat)
        } else {
            try await startLegacy(locale: locale, input: input, inputFormat: inputFormat)
        }
        engine.prepare()
        try engine.start()
        isRunning = true
    }

    /// Stops capture, waits for the last words to finalize, and returns everything heard.
    func stop() async -> String {
        guard audioEngine != nil else { return "" }
        isRunning = false
        // Stop first, then pull the tap: removing it while CoreAudio's IO thread is still mid-cycle lets
        // that thread call a callback that is already gone (SIGSEGV at 0x0 on the IOThread).
        audioEngine?.stop()
        audioEngine?.inputNode.removeTap(onBus: 0)
        if let analyzer {
            feeder?.finish()
            try? await analyzer.finalizeAndFinishThroughEndOfInput()
            await resultsTask?.value
        } else if sfRequest != nil {
            sfRequest?.endAudio()
            let deadline = Date().addingTimeInterval(2.0)
            while !sfDone, Date() < deadline { try? await Task.sleep(for: .milliseconds(50)) }
        }
        let text = Self.join(finalText, volatileText)
        cleanup()
        return text
    }

    func cancel() async {
        isRunning = false
        // Stop first, then pull the tap: removing it while CoreAudio's IO thread is still mid-cycle lets
        // that thread call a callback that is already gone (SIGSEGV at 0x0 on the IOThread).
        audioEngine?.stop()
        audioEngine?.inputNode.removeTap(onBus: 0)
        feeder?.finish()
        if let analyzer { await analyzer.cancelAndFinishNow() }
        resultsTask?.cancel()
        sfTask?.cancel()
        cleanup()
    }

    private func cleanup() {
        audioEngine = nil; analyzer = nil; transcriber = nil; feeder = nil; resultsTask = nil
        sfRecognizer = nil; sfRequest = nil; sfTask = nil
        finalText = ""; volatileText = ""
    }

    // MARK: SpeechAnalyzer path

    private static func analyzerSupports(_ locale: Locale) async -> Bool {
        guard SpeechTranscriber.isAvailable else { return false }
        return await SpeechTranscriber.supportedLocale(equivalentTo: locale) != nil
    }

    private func startAnalyzer(locale: Locale, input: AVAudioInputNode, inputFormat: AVAudioFormat) async throws {
        let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) ?? locale
        let t = SpeechTranscriber(locale: supported, preset: .progressiveTranscription)
        transcriber = t
        if let req = try await AssetInventory.assetInstallationRequest(supporting: [t]) {
            try await req.downloadAndInstall()
        }
        let a = SpeechAnalyzer(modules: [t])
        analyzer = a
        let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [t])
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        let feeder = AudioFeeder(continuation: continuation, inputFormat: inputFormat, targetFormat: format)
        self.feeder = feeder

        resultsTask = Task { [weak self] in
            do {
                for try await result in t.results {
                    let text = String(result.text.characters)
                    let isFinal = result.isFinal
                    await MainActor.run { self?.handleAnalyzer(text: text, isFinal: isFinal) }
                }
            } catch {
                // Stream ended (cancel/finish) — nothing to do.
            }
        }
        try await a.start(inputSequence: stream)
        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { @Sendable buffer, _ in feeder.feed(buffer) }
    }

    private func handleAnalyzer(text: String, isFinal: Bool) {
        if isFinal {
            finalText = Self.join(finalText, text)
            volatileText = ""
        } else {
            volatileText = text
        }
        onUpdate?(Update(finalText: finalText, volatileText: volatileText))
    }

    // MARK: SFSpeechRecognizer fallback

    private func startLegacy(locale: Locale, input: AVAudioInputNode, inputFormat: AVAudioFormat) async throws {
        let auth = await withCheckedContinuation { (c: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
            SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) }
        }
        guard auth == .authorized else { throw DictationError.speechNotAuthorized }
        guard let rec = SFSpeechRecognizer(locale: locale) ?? SFSpeechRecognizer(), rec.isAvailable else {
            throw DictationError.unavailable
        }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        if rec.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
        sfRecognizer = rec
        sfRequest = req
        sfTask = rec.recognitionTask(with: req) { [weak self] result, error in
            Task { @MainActor in
                guard let self else { return }
                if let r = result {
                    let t = r.bestTranscription.formattedString
                    if r.isFinal { self.finalText = t; self.volatileText = ""; self.sfDone = true } else { self.volatileText = t }
                    self.onUpdate?(Update(finalText: self.finalText, volatileText: self.volatileText))
                }
                if error != nil { self.sfDone = true }
            }
        }
        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { @Sendable buffer, _ in req.append(buffer) }
    }

    // MARK: Helpers

    static func join(_ a: String, _ b: String) -> String {
        let b2 = b.trimmingCharacters(in: .whitespaces)
        if a.isEmpty { return b2 }
        if b2.isEmpty { return a }
        if a.hasSuffix(" ") || b2.first.map({ ".,!?;:)]}".contains($0) }) == true { return a + b2 }
        return a + " " + b2
    }
}

enum DictationError: LocalizedError {
    case noMicrophone, speechNotAuthorized, unavailable
    var errorDescription: String? {
        switch self {
        case .noMicrophone: return "No microphone input available."
        case .speechNotAuthorized: return "Speech recognition not authorized. Allow it in System Settings › Privacy & Security."
        case .unavailable: return "Speech recognition is unavailable for this language."
        }
    }
}

/// Runs on the audio thread: converts mic buffers to the analyzer's format and feeds the stream.
final class AudioFeeder: @unchecked Sendable {
    private let continuation: AsyncStream<AnalyzerInput>.Continuation
    private let converter: AVAudioConverter?
    private let targetFormat: AVAudioFormat?

    init(continuation: AsyncStream<AnalyzerInput>.Continuation, inputFormat: AVAudioFormat, targetFormat: AVAudioFormat?) {
        self.continuation = continuation
        if let t = targetFormat, t != inputFormat {
            self.converter = AVAudioConverter(from: inputFormat, to: t)
            self.targetFormat = t
        } else {
            self.converter = nil
            self.targetFormat = nil
        }
    }

    func feed(_ buffer: AVAudioPCMBuffer) {
        guard let converter, let targetFormat else {
            continuation.yield(AnalyzerInput(buffer: buffer))
            return
        }
        let ratio = targetFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return }
        var consumed = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, outStatus in
            if consumed { outStatus.pointee = .noDataNow; return nil }
            consumed = true
            outStatus.pointee = .haveData
            return buffer
        }
        if status != .error, out.frameLength > 0 { continuation.yield(AnalyzerInput(buffer: out)) }
    }

    func finish() { continuation.finish() }
}
