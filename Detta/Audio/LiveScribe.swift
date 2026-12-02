import AVFoundation
import Foundation

/// ElevenLabs Scribe live: the audio goes up while the key is held, so letting go only waits
/// for the last chunk. Measured on six real dictations streamed at speaking pace: the final
/// text came back 0.16-0.25 s after the release, against 0.38 s for Groq's turbo Whisper on
/// the whole file, with better punctuation (2026-11-17).
///
/// Any failure returns nil from `finish`, and the caller falls back to Groq, which still has
/// the whole recording.
final class LiveScribe: @unchecked Sendable {
    static let modelName = "scribe_v3_live"

    private let lock = NSLock()
    private var socket: URLSessionWebSocketTask?
    /// Audio captured but not sent yet: everything before the session opens, then small runs.
    private var pending = Data()
    private var isOpen = false
    private var isFinishing = false
    private var committed: [String] = []
    private var waiter: CheckedContinuation<String?, Never>?
    private var openedAt: Date?
    /// Set once the run has an outcome; later errors and the timeout change nothing.
    private var settled = false
    /// Bumped on every `start`. Callbacks carry the run they belong to, because the last run's
    /// timeout and its closing socket's error both land after the next run has started: they
    /// settled the new run, whose `finish` then returned nil at once and fell back to Groq
    /// (3 of 13 dictations on 2026-11-17, logged as "open in 0.22s").
    private var run = 0
    private(set) var status = "off"
    /// What has been heard so far, committed segments plus the running partial, for the badge.
    /// Called on the socket's queue.
    var onPartial: (@Sendable (String) -> Void)?

    /// About 100 ms of 16 kHz Int16 mono: one message per tenth of a second, not per callback.
    private static let chunkBytes = WAV.sampleRate * 2 / 10
    /// Silence sent before the commit. Without it the last syllable was dropped ("incredibi").
    private static let tailBytes = WAV.sampleRate * 2 * 3 / 10

    static func request(apiKey: String, language: String?, terms: [String]) -> URLRequest {
        var components = URLComponents(string: "wss://api.elevenlabs.io/v1/speech-to-text/realtime")!
        var items = [
            URLQueryItem(name: "model_id", value: modelName),
            URLQueryItem(name: "audio_format", value: "pcm_\(WAV.sampleRate)"),
            URLQueryItem(name: "commit_strategy", value: "manual"),
        ]
        if let language { items.append(URLQueryItem(name: "language_code", value: language)) }
        items += terms.map { URLQueryItem(name: "keyterms", value: $0) }
        components.queryItems = items
        var request = URLRequest(url: components.url!)
        request.setValue(apiKey, forHTTPHeaderField: "xi-api-key")
        return request
    }

    func start(apiKey: String, language: String?, terms: [String]) {
        cancel()
        let socket = URLSession.shared.webSocketTask(with: Self.request(apiKey: apiKey, language: language, terms: terms))
        let run = lock.withLock { () -> Int in
            self.run += 1
            self.socket = socket
            pending.removeAll(keepingCapacity: true)
            committed.removeAll()
            isOpen = false
            isFinishing = false
            settled = false
            openedAt = Date()
            status = "connecting"
            return self.run
        }
        socket.resume()
        receive(on: socket, run: run)
    }

    /// Called on the capture queue with 16 kHz mono Int16 buffers.
    func append(_ buffer: AVAudioPCMBuffer) {
        guard let channel = buffer.int16ChannelData else { return }
        let bytes = Data(bytes: channel[0], count: Int(buffer.frameLength) * MemoryLayout<Int16>.size)
        lock.withLock {
            guard socket != nil, !isFinishing else { return }
            pending.append(bytes)
            if isOpen, pending.count >= Self.chunkBytes { flushLocked(commit: false) }
        }
    }

    /// Commits what was said and waits for the text. Nil means fall back.
    func finish(timeout: Duration = .seconds(3)) async -> String? {
        let text = await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            let run = lock.withLock { () -> Int? in
                guard socket != nil, !settled else { return nil }
                waiter = continuation
                isFinishing = true
                pending.append(Data(count: Self.tailBytes))
                // Not open yet: the flush happens on `session_started`, with the commit.
                if isOpen { flushLocked(commit: true) }
                return self.run
            }
            guard let run else { return continuation.resume(returning: nil) }
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                self?.resolve(nil, status: "timed out", run: run)
            }
        }
        cancelSocket()
        return text
    }

    func cancel() {
        resolve(nil, status: "cancelled")
        cancelSocket()
    }

    private func cancelSocket() {
        let old = lock.withLock { () -> URLSessionWebSocketTask? in
            defer { socket = nil }
            return socket
        }
        old?.cancel(with: .normalClosure, reason: nil)
    }

    /// Must hold `lock`.
    private func flushLocked(commit: Bool) {
        guard let socket, !pending.isEmpty || commit else { return }
        let run = self.run
        let message: [String: Any] = [
            "message_type": "input_audio_chunk",
            "audio_base_64": pending.base64EncodedString(),
            "commit": commit,
            "sample_rate": WAV.sampleRate,
        ]
        pending.removeAll(keepingCapacity: true)
        guard let data = try? JSONSerialization.data(withJSONObject: message),
              let text = String(data: data, encoding: .utf8) else { return }
        socket.send(.string(text)) { [weak self] error in
            if let error { self?.resolve(nil, status: "send failed: \(error.localizedDescription)", run: run) }
        }
    }

    private func receive(on socket: URLSessionWebSocketTask, run: Int) {
        socket.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                self.resolve(nil, status: "socket: \(error.localizedDescription)", run: run)
            case .success(let message):
                guard case .string(let text) = message,
                      let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                      let type = json["message_type"] as? String else { return self.receive(on: socket, run: run) }
                guard self.lock.withLock({ self.run == run }) else { return }
                self.handle(type: type, text: json["text"] as? String, raw: text, run: run)
                self.receive(on: socket, run: run)
            }
        }
    }

    private func handle(type: String, text: String?, raw: String, run: Int) {
        switch type {
        case "session_started":
            lock.withLock {
                isOpen = true
                status = String(format: "open in %.2fs", Date().timeIntervalSince(openedAt ?? Date()))
                flushLocked(commit: isFinishing)
            }
        case "partial_transcript":
            guard let text, !text.isEmpty else { return }
            let heard = lock.withLock { (committed + [text]).joined(separator: " ") }
            onPartial?(heard)
        case "committed_transcript", "committed_transcript_with_timestamps":
            let done = lock.withLock { () -> String? in
                if let text, !text.isEmpty { committed.append(text) }
                return isFinishing ? committed.joined(separator: " ") : nil
            }
            if let done { resolve(done.isEmpty ? nil : done, status: "done", run: run) }
        case let other where other.contains("error"):
            resolve(nil, status: String(raw.prefix(160)), run: run)
        default:
            break
        }
    }

    /// `run` nil means the current one, for `cancel`, which always speaks for the present.
    private func resolve(_ text: String?, status: String, run: Int? = nil) {
        let waiter = lock.withLock { () -> CheckedContinuation<String?, Never>? in
            guard !settled, run == nil || run == self.run else { return nil }
            settled = true
            self.status = status
            defer { self.waiter = nil }
            return self.waiter
        }
        waiter?.resume(returning: text)
    }
}
