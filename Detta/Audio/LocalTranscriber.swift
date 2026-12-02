import AVFoundation
import Foundation
import Speech

/// On-device transcription, fed while the user is still speaking.
///
/// This exists because the network round trip was the whole latency budget. Groq's Whisper is
/// two serial requests away from the cursor, each with a measured floor of ~280 ms of server
/// wait, and nothing could start until the key was released. `SpeechAnalyzer` runs locally and
/// takes audio as it arrives, so by the time the key comes up the transcript is already there.
///
/// Measured on the same Italian clips, from the last audio buffer to the finished text:
///
///      8s of speech   Groq large-v3 1.06s   Groq turbo 0.28s   on device 0.13s
///     56s             Groq large-v3 13.5s   Groq turbo 1.40s   on device 0.39s
///
/// Content matches Whisper (85 words against 87 on a 24s clip, the difference being "e" turned
/// into a full stop). Punctuation is a little rougher, which the style pass normalises anyway.
final class LocalTranscriber: @unchecked Sendable {
    /// Auto-detect is a Whisper feature: this needs to be told a language up front.
    static func locale(for code: String) async -> Locale? {
        guard !code.isEmpty else { return nil }
        let supported = await SpeechTranscriber.supportedLocales
        return supported.first { $0.language.languageCode?.identifier == code }
    }

    /// Downloads the language model if it is not there yet. Safe to call on every launch.
    static func prepare(for locale: Locale) async {
        let module = SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                       reportingOptions: [], attributeOptions: [])
        if await AssetInventory.status(forModules: [module]) != .installed {
            let request = try? await AssetInventory.assetInstallationRequest(supporting: [module])
            try? await request?.downloadAndInstall()
        }
        _ = try? await AssetInventory.reserve(locale: locale)
    }

    /// The format the analyzer wants, which happens to be exactly what `AudioCapture` already
    /// produces for the WAV: 16 kHz mono Int16. So the recording path needs no second conversion.
    ///
    /// Asked of the locale that will actually run. It used to ask English as a stand-in, and
    /// with the English model absent from the Mac the answer was nil, which quietly sent every
    /// dictation to Groq.
    static func inputFormat(for locale: Locale) async -> AVAudioFormat? {
        let module = SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                       reportingOptions: [], attributeOptions: [])
        return await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module])
    }

    private var analyzer: SpeechAnalyzer?
    private var feed: AsyncStream<AnalyzerInput>.Continuation?
    private var collector: Task<String, Error>?
    /// Audio that arrived before the analyzer finished starting. Setting it up is async and the
    /// microphone is already live, so without this the first word of every dictation is lost.
    private var pending: [AVAudioPCMBuffer] = []
    private var pendingFrames: AVAudioFrameCount = 0
    /// How much audio may wait for a slow start, in seconds. Capped by duration, not by
    /// buffer count: a count of 200 meant 17 s with the old audio engine's buffers and 2 s
    /// with the capture session's 512-frame ones, and everything said past that, while the
    /// model was still loading, silently fell out of the middle of the transcript.
    private static let maxPendingSeconds: Double = 60
    private let lock = NSLock()

    /// Throws if the model is missing or the locale is unsupported, so the caller can fall back
    /// to Groq rather than lose the utterance.
    func start(locale: Locale, format: AVAudioFormat) async throws {
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                            reportingOptions: [], attributeOptions: [])
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        let analyzer = SpeechAnalyzer(modules: [transcriber])

        // Loads the model before the first word instead of during it.
        try await analyzer.prepareToAnalyze(in: format)

        collector = Task {
            var text = ""
            for try await result in transcriber.results where result.isFinal {
                text += String(result.text.characters)
            }
            return text
        }
        try await analyzer.start(inputSequence: stream)

        lock.lock()
        self.analyzer = analyzer
        self.feed = continuation
        let backlog = pending
        pending.removeAll()
        pendingFrames = 0
        lock.unlock()
        for buffer in backlog { continuation.yield(AnalyzerInput(buffer: buffer)) }
    }

    /// Called from the audio thread. `AsyncStream` buffers without bound, so this never blocks
    /// the render callback.
    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        if let feed {
            lock.unlock()
            feed.yield(AnalyzerInput(buffer: buffer))
            return
        }
        // Capped: if the analyzer never starts, this must not grow for the whole dictation.
        if Double(pendingFrames) < Self.maxPendingSeconds * buffer.format.sampleRate {
            pending.append(buffer)
            pendingFrames += buffer.frameLength
        } else {
            overflowed = true
        }
        lock.unlock()
    }

    /// Set when audio had to be dropped before the analyzer started. Its transcript then has
    /// a hole in it, so `finish()` hands back nil and Groq, which has the whole recording,
    /// transcribes instead.
    private var overflowed = false

    /// Nil when nothing usable came out, which is the signal to fall back to Groq.
    func finish() async -> String? {
        guard let analyzer, let collector else { return nil }
        let dropped = lock.withLock { overflowed }
        feed?.finish()
        try? await analyzer.finalizeAndFinishThroughEndOfInput()
        let text = (try? await collector.value)?.trimmingCharacters(in: .whitespacesAndNewlines)
        reset()
        return dropped || (text?.isEmpty ?? true) ? nil : text
    }

    func cancel() {
        feed?.finish()
        collector?.cancel()
        let running = analyzer
        Task { await running?.cancelAndFinishNow() }
        reset()
    }

    private func reset() {
        lock.lock()
        analyzer = nil
        feed = nil
        collector = nil
        pending.removeAll()
        pendingFrames = 0
        overflowed = false
        lock.unlock()
    }
}

/// Which engine turns speech into text.
enum TranscriptionEngine: String, CaseIterable, Identifiable {
    case onDevice
    case groq
    /// Parakeet ultra on this Mac, for dictation and Scribe. Verbatim stays on Groq.
    case parakeet
    /// ElevenLabs Scribe live, streamed while the key is held. Every mode, verbatim included.
    case elevenLabs

    var id: String { rawValue }

    var title: String {
        switch self {
        case .onDevice: return "Apple, on this Mac"
        case .groq: return "Groq Whisper"
        case .parakeet: return "Parakeet, on this Mac"
        case .elevenLabs: return "ElevenLabs Scribe, live"
        }
    }

    private static let key = "transcriptionEngine"

    static var current: TranscriptionEngine {
        get { TranscriptionEngine(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .onDevice }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }
}
