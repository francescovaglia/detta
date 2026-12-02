import FluidAudio
import Foundation

/// Parakeet ultra on this Mac, through FluidAudio, on the finished recording.
///
/// Not fed while the user speaks like `LocalTranscriber`: it does not need to be. On 44 real
/// dictations (337 s of audio) it took 0.06 s median per clip, 0.28 s at most, against 0.46 s
/// for Groq, and matched Groq word for word on 22 of them. Where they disagreed Parakeet was
/// right about as often, but it writes numbers and codes as words, hence `SpokenNumbers`.
///
/// No custom vocabulary: FluidAudio's boosting bent ordinary words into the list ("dimmi"
/// became "Timmy", "ora" "OTA") and made it worse, identical to Groq on 15 of 44 instead of 22.
actor ParakeetTranscriber {
    static let shared = ParakeetTranscriber()
    static let modelName = "parakeet ultra"

    private static let version = AsrModelVersion.ultra
    private var loading: Task<AsrManager, Error>?
    /// The last transcription queued. The live preview and the final pass share one model, and
    /// an actor lets a second call in while the first is suspended, so each waits its turn.
    private var queue: Task<Void, Never>?

    /// Loads the model, downloading it (about 600 MB) the first time. Called when the engine
    /// is picked and at launch, because doing it on the first dictation is a stall of seconds.
    @discardableResult
    func prepare() async throws -> AsrManager {
        if let loading { return try await loading.value }
        let task = Task {
            let began = Date()
            do {
                let models = try await AsrModels.downloadAndLoad(version: Self.version)
                let manager = AsrManager(config: ASRConfig(
                    tdtConfig: TdtConfig(blankId: Self.version.blankId),
                    encoderHiddenSize: Self.version.encoderHiddenSize
                ))
                try await manager.loadModels(models)
                RunLog.append(["event": "parakeet loaded", "seconds": Date().timeIntervalSince(began)])
                return manager
            } catch {
                RunLog.append(["event": "parakeet load failed", "error": error.localizedDescription,
                               "seconds": Date().timeIntervalSince(began)])
                throw error
            }
        }
        loading = task
        do {
            return try await task.value
        } catch {
            // A failed load is not cached: the next dictation tries again (network back, disk freed).
            loading = nil
            throw error
        }
    }

    /// Lets the model go when another engine is picked: loaded it holds hundreds of MB, and
    /// nothing else would ever release it before Detta quits. Picking Parakeet again reloads it.
    func unload() async {
        let task = loading
        loading = nil
        guard let manager = try? await task?.value else { return }
        // A transcription already queued finishes first; one queued after this reloads.
        await queue?.value
        await manager.cleanup()
        RunLog.append(["event": "parakeet unloaded"])
    }

    /// The transcript with numbers back in digits, or nil when nothing was heard.
    func transcribe(wav: Data) async throws -> String? {
        let previous = queue
        let turn = Task { () async throws -> String? in
            await previous?.value
            return try await self.run(wav: wav)
        }
        queue = Task { _ = try? await turn.value }
        return try await turn.value
    }

    private func run(wav: Data) async throws -> String? {
        let manager = try await prepare()
        // `AudioCapture` hands over 16 kHz mono Int16 behind a 44-byte header, which is
        // exactly the rate the model wants: only the sample type changes.
        let samples = wav.dropFirst(44).withUnsafeBytes { raw in
            stride(from: 0, to: raw.count - 1, by: 2).map {
                Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: $0, as: Int16.self))) / 32_768
            }
        }
        var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        let text = try await manager.transcribe(samples, decoderState: &state).text
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : SpokenNumbers.normalize(text)
    }
}
