import AVFoundation
import AppKit
import Foundation
import SwiftUI

/// The whole product in one object: hold the hotkey, speak, get styled text at the cursor.
@MainActor
final class DictationController: ObservableObject {
    static let shared = DictationController()

    enum Phase: Equatable {
        case idle
        case recording
        case thinking
        case failed(String)
    }

    /// The LifeOS agent, which runs beside dictation rather than inside it: once the words
    /// are heard the hotkey is free again, so the next dictation can start while the agent
    /// is still busy in another app.
    enum AgentState: Equatable {
        /// Acting in `app` ("browser" for the default one), described by `label`.
        case working(app: String?, label: String)
        case done(String)
        case failed(String)
    }

    @Published private(set) var agent: AgentState?
    /// Where the agent wants to show something ("click here"), in screen coordinates.
    @Published private(set) var agentPoint: NSPoint?
    private var screenshotTask: Task<ScreenShot.Shot?, Never>?
    private let speech = AVSpeechSynthesizer()

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var lastInsertion: String?
    /// The last five texts typed, newest first, for the menu's Recent list. Kept in Detta
    /// rather than on the clipboard, whose history belongs to the user.
    @Published private(set) var recent: [String] = UserDefaults.standard.stringArray(forKey: DictationController.recentKey) ?? []
    private static let recentKey = "recentInsertions"
    /// What Parakeet has heard so far, shown in the badge while recording. Nil with any other
    /// engine, and in verbatim, which never goes to Parakeet.
    @Published private(set) var liveText: String?
    /// Live input level, 0...1, for the recording indicator.
    @Published private(set) var level: Float = 0
    /// What the utterance in flight is for. Published because the badge has to say which mode
    /// is armed: the chords differ by one modifier, and the cost of getting it wrong is an
    /// instruction typed into an email.
    @Published private(set) var mode: PushToTalk.Mode = .dictate
    /// The run was started hands free and keeps going until the chord is pressed again.
    @Published private(set) var isLatched = false
    /// What the last dictation actually saw and did. The only honest way to tell whether the
    /// Accessibility side is working: it reports the app, the context it read and the path
    /// the text took in.
    @Published private(set) var lastRun: RunReport?
    /// Groq quota, keyed by model, as reported by the last response from each.
    @Published private(set) var quota: [String: GroqClient.RateLimit] = [:]
    /// What the correction learner saw and decided after the last dictation. Published so the
    /// Activity tab can say why a word was or was not picked up, instead of leaving the user
    /// unable to tell a working learner from a broken one.
    @Published private(set) var lastLearning: CorrectionLearner.Report?
    /// Archived recording of the last dictation, which is the one a correction belongs to.
    private var lastAudio: String?
    /// Why the last style pass failed, or nil when it worked.
    ///
    /// Falling back to the raw transcript is right, losing the words would be worse. Doing it
    /// silently is not: Groq retired the model this app asked for and every dictation came out
    /// unstyled for days with nothing anywhere saying so.
    @Published private(set) var styleFailure: String?
    @Published var rules: StyleRules = .load() {
        didSet { try? rules.save() }
    }

    /// The language sent to Whisper. Empty means let it detect, which is a worse default than
    /// it sounds and is offered mainly so it can be ruled out.
    ///
    /// Measured against the live API on short Italian clips: the `language` parameter is the
    /// only thing that moves detection. Wrapping the vocabulary prompt in Italian did nothing,
    /// and a clip detected as English came back as "Sembra Hesera Abistanza Bravo Dai". Pinning
    /// costs almost nothing in the other direction: clear English pinned to Italian still
    /// transcribes as correct English, it is merely labelled Italian. So one pinned language
    /// beats free detection for a bilingual speaker, which is why the old multi-select is gone.
    @Published var language: String = DictationController.storedLanguage {
        didSet { UserDefaults.standard.set(language, forKey: DictationController.languageKey) }
    }

    private static let languageKey = "transcriptionLanguage"

    /// Defaults to the language of the Mac rather than to detection, and carries over the first
    /// entry of the old multi-select list if one was saved.
    private static var storedLanguage: String {
        if let saved = UserDefaults.standard.string(forKey: languageKey) { return saved }
        if let legacy = UserDefaults.standard.stringArray(forKey: "transcriptionLanguages")?.first {
            return legacy
        }
        let system = Locale.preferredLanguages.first.flatMap { Locale(identifier: $0).language.languageCode?.identifier }
        let chosen = SpokenLanguage.supported.contains { $0.code == system } ? (system ?? "en") : "en"
        // Written down straight away, so changing the Mac's language later does not quietly
        // change what the user dictates in.
        UserDefaults.standard.set(chosen, forKey: languageKey)
        return chosen
    }

    private var pinnedLanguage: String? {
        language.isEmpty ? nil : language
    }

    private let hotkey = PushToTalk()
    private let audio = AudioCapture()
    private let local = LocalTranscriber()
    private let scribe = LiveScribe()
    /// Set up once at launch: asking for it is async and the answer never changes.
    private var localFormat: AVAudioFormat?
    private var localStart: Task<Void, Never>?
    private var localIsRunning = false
    private var contextTask: Task<FocusContext?, Never>?
    private var trustTimer: Timer?

    var hasAPIKey: Bool { Keychain.groqAPIKey?.isEmpty == false }

    /// Without a Groq key Detta still dictates: this Mac transcribes (unless ElevenLabs or
    /// Parakeet is set up) and the words go in as heard, with no rewrite. Only Scribe, whose
    /// whole job is the model's answer, needs the key. So someone trying the app can start
    /// before signing up anywhere.
    private var isKeyless: Bool { !hasAPIKey }

    /// The language the on-device analyzer listens in. It cannot detect, so "detect
    /// automatically" falls back to the Mac's own language for it.
    private var localLanguage: String {
        if !language.isEmpty { return language }
        let system = Locale.preferredLanguages.first.flatMap { Locale(identifier: $0).language.languageCode?.identifier }
        return SpokenLanguage.supported.contains { $0.code == system } ? (system ?? "en") : "en"
    }
    var isHotkeyActive: Bool { hotkey.isTrusted }

    func startListeningForHotkey() {
        hotkey.onPress = { [weak self] mode, latched in
            // Without LifeOS there is no agent to hand the words to; ⌥⌘ then means Scribe.
            let mode = mode == .agent && !Self.agentIsAvailable ? .command : mode
            self?.beginRecording(mode, latched: latched)
        }
        hotkey.onRelease = { [weak self] in self?.finishRecording() }
        hotkey.onCancel = { [weak self] in self?.cancelRecording() }
        hotkey.onLatch = { [weak self] in
            guard let self, self.phase == .recording else { return }
            self.isLatched = true
        }
        hotkey.onCommit = { MainActor.assumeIsolated { CorrectionLearner.commit() } }
        CorrectionLearner.onReport = { [weak self] report in
            self?.lastLearning = report
            // Hand fixes are the closest thing to a true transcript, so the bench can score a
            // transcriber on the words the user had to put right, not only against Groq.
            guard !report.outcomes.isEmpty else { return }
            RunLog.append([
                "event": "correction",
                "at": ISO8601DateFormatter().string(from: report.at),
                "audio": self?.lastAudio as Any,
                "inserted": report.inserted,
                "observed": report.observed as Any,
                "pairs": report.outcomes.map { [$0.heard, $0.corrected, $0.verdict] },
            ])
        }
        audio.levelHandler = { [weak self] level in self?.level = level }

        // Fetch the analyzer's format and pull down the language model, both once, in the
        // background. Doing either on the first dictation would show up as a stall.
        Task { [weak self] in
            guard let code = self?.localLanguage, let locale = await LocalTranscriber.locale(for: code) else { return }
            await LocalTranscriber.prepare(for: locale)
            self?.localFormat = await LocalTranscriber.inputFormat(for: locale)
        }
        if TranscriptionEngine.current == .parakeet {
            Task { try? await ParakeetTranscriber.shared.prepare() }
        }

        hotkey.requestTrust()
        if !activateHotkey() { phase = .failed(Self.accessibilityMissing) }
        // Trust is granted outside the app with nothing to tell us when, and the system can
        // drop a live tap (at login, after sleep) just as silently. One cheap check covers both.
        trustTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reviveHotkey() }
        }
    }

    private static let accessibilityMissing = "Grant Accessibility access to Detta in System Settings."

    private func reviveHotkey() {
        guard !hotkey.isAlive else { return }
        let hadTap = hotkey.hasTap
        hotkey.stop()
        guard activateHotkey() else { return }
        if hadTap {
            RunLog.append(["event": "hotkey_revived", "at": ISO8601DateFormatter().string(from: Date())])
        }
        if phase == .failed(Self.accessibilityMissing) { clearError() }
    }

    func stopListeningForHotkey() {
        trustTimer?.invalidate()
        trustTimer = nil
        hotkey.stop()
    }

    private func activateHotkey() -> Bool {
        hotkey.isTrusted && hotkey.start()
    }

    // MARK: - Capture

    private func beginRecording(_ mode: PushToTalk.Mode = .dictate, latched: Bool = false) {
        guard phase != .recording else { return }
        if isKeyless, mode == .command {
            phase = .failed("Scribe needs a Groq key. Add one in Detta › Settings.")
            return
        }

        // Read the focus off the main thread while the user is still speaking: walking a web
        // page can take a few hundred IPC round trips, and the indicator must not stutter.
        // Scribe reads deeper: the material an instruction acts on is rarely in the field
        // being typed into.
        let deep = mode == .command || mode == .agent
        contextTask = Task.detached(priority: .userInitiated) { FocusContext.current(deep: deep) }
        // A new utterance silences the last answer: talking over it is the way to interrupt.
        speech.stopSpeaking(at: .immediate)
        // The screen as it is when the key goes down, before the badge or the agent changes it.
        screenshotTask = mode == .agent ? Task { await ScreenShot.capture() } : nil
        self.mode = mode
        isLatched = latched

        // Attached per run, not once. The analyzer queues whatever arrives before it has
        // finished starting, so feeding it during a run that will never start it leaves that
        // audio in the queue, waiting to be flushed into the front of the next dictation.
        let scribe = self.scribe
        audio.bufferHandler = usesLiveScribe ? { buffer in scribe.append(buffer) }
            : usesLocalTranscriber ? { [weak self] buffer in self?.local.append(buffer) } : nil
        if usesLiveScribe, let key = Keychain.elevenLabsAPIKey {
            // The badge's running text: the same reading the final commit will give.
            scribe.onPartial = { [weak self] text in
                Task { @MainActor in
                    guard let self, self.phase == .recording else { return }
                    self.liveText = text
                }
            }
            scribe.start(apiKey: key, language: pinnedLanguage, terms: Vocabulary.terms)
        }

        // The badge goes up first, then the audio stack, and neither the chime nor the session
        // start runs on the main thread: both block for 100-330 ms and the badge animates
        // through exactly that window. The session start is queued now, not later, so the
        // first words are not clipped.
        phase = .recording
        Feedback.playStart()
        audio.startInBackground { [weak self] error in
            guard let self, self.phase == .recording else { return }
            self.localStart?.cancel()
            self.local.cancel()
            self.scribe.cancel()
            _ = self.stopLivePreview()
            self.phase = .failed(error.localizedDescription)
        }
        startLocalTranscription()
        startLivePreview()
    }

    private var livePreview: Task<Void, Never>?
    private var liveRuns = 0, liveFailures = 0, liveSeconds = 0.0

    /// Transcribes the recording so far every half second while the key is held, when the
    /// final transcript will come from Parakeet too, so what the badge shows is what lands.
    ///
    /// The whole clip again each time rather than a streaming model: Parakeet takes 0.05 s on
    /// a dictation, so it is cheap, and it is the same reading the final pass will make.
    /// ponytail: only the last 10 s are re-read, which keeps the cost flat on long dictations;
    /// the badge shows the tail of one line anyway.
    private func startLivePreview() {
        liveText = nil
        liveRuns = 0
        liveFailures = 0
        liveSeconds = 0
        guard mode != .raw, TranscriptionEngine.current == .parakeet else { return }
        livePreview = Task { [weak self] in
            var heard = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, !Task.isCancelled, self.phase == .recording else { return }
                let (wav, total) = self.audio.recent(seconds: 10)
                // Nothing new, or under half a second: nothing worth reading yet.
                guard total != heard, total >= WAV.sampleRate else { continue }
                heard = total
                let began = Date()
                do {
                    let text = try await ParakeetTranscriber.shared.transcribe(wav: wav)
                    guard !Task.isCancelled else { return }
                    self.liveRuns += 1
                    self.liveSeconds += Date().timeIntervalSince(began)
                    if let text { self.liveText = text }
                } catch {
                    self.liveFailures += 1
                }
            }
        }
    }

    /// Stops the preview and says how it went, for the run log.
    private func stopLivePreview() -> String? {
        livePreview?.cancel()
        livePreview = nil
        liveText = nil
        guard liveRuns + liveFailures > 0 else { return nil }
        return String(format: "%d previews, %.2fs each, %d failed",
                      liveRuns, liveRuns > 0 ? liveSeconds / Double(liveRuns) : 0, liveFailures)
    }

    /// Transcribes while the user is still talking, so the key release costs only the tail.
    ///
    /// Buffers reach `local` from the audio tap regardless; they queue until this finishes
    /// starting, which is why the first word survives the async setup.
    /// Verbatim always goes to Groq, whatever the engine setting says: with no rewrite behind
    /// it there is nothing to tidy a rougher transcript, so the mode that inserts the words
    /// untouched is the one that needs the better transcriber.
    /// Streams to ElevenLabs while the key is held, in every mode: unlike the on-device engine
    /// it is the more accurate transcriber, so verbatim has no reason to avoid it.
    private var usesLiveScribe: Bool {
        TranscriptionEngine.current == .elevenLabs && Keychain.elevenLabsAPIKey != nil
    }

    private var usesLocalTranscriber: Bool {
        if isKeyless {
            // Nothing in the cloud to fall back on, so this Mac transcribes whenever the user
            // has not set up ElevenLabs or Parakeet, verbatim included.
            return !usesLiveScribe && TranscriptionEngine.current != .parakeet
        }
        return mode != .raw && TranscriptionEngine.current == .onDevice
    }

    private func startLocalTranscription() {
        localIsRunning = false
        localStatus = usesLocalTranscriber ? "no audio format yet" : "off"
        guard usesLocalTranscriber, let format = localFormat else { return }
        localStatus = "starting"
        let began = Date()
        localStart = Task { [weak self] in
            guard let self, let locale = await LocalTranscriber.locale(for: self.localLanguage) else {
                self?.localStatus = "no model for this language"
                return
            }
            do {
                try await self.local.start(locale: locale, format: format)
                self.localIsRunning = true
                self.localStatus = String(format: "started in %.2fs", Date().timeIntervalSince(began))
            } catch {
                // Falls through to Groq, which still has the whole recording.
                self.localIsRunning = false
                self.localStatus = "failed: \(error.localizedDescription)"
            }
        }
    }

    /// What became of the on-device transcriber on the last run, for the run log. It falls
    /// back to Groq silently by design, which also made it impossible to tell it had stopped.
    private var localStatus = "off"

    func cancelRecording() {
        contextTask?.cancel()
        localStart?.cancel()
        local.cancel()
        scribe.cancel()
        localIsRunning = false
        _ = stopLivePreview()
        _ = audio.stop(minimumDuration: .infinity)
        Feedback.playStop()
        level = 0
        phase = .idle
    }

    private func finishRecording() {
        let wav = audio.stop()
        let live = stopLivePreview()
        Feedback.playStop()
        level = 0
        guard let wav else {
            phase = .idle
            return
        }
        phase = .thinking
        let pending = contextTask
        let language = pinnedLanguage
        let vocabulary = Vocabulary.promptHint
        let terms = Vocabulary.terms

        let starting = localStart
        let mode = self.mode
        let streamed = usesLiveScribe
        Task { [weak self] in
            // The analyzer has to have finished starting before it can be finished.
            await starting?.value
            guard let self else { return }
            var heard: (text: String, model: String)?
            if streamed {
                heard = await self.scribe.finish().map { ($0, LiveScribe.modelName) }
                self.localStatus = "elevenlabs: \(self.scribe.status)"
            } else if self.localIsRunning, let text = await self.local.finish() {
                heard = (text, "on this Mac")
            }
            self.localIsRunning = false
            let context = await pending?.value ?? nil
            let match = self.rules.match(for: context)
            await self.process(
                wav: wav, context: context, rule: match.label,
                prompt: match.prompt, language: language, vocabulary: vocabulary,
                terms: terms, alreadyHeard: heard, mode: mode, live: live
            )
        }
    }

    private func process(
        wav: Data, context: FocusContext?, rule: String,
        prompt: String, language: String?, vocabulary: String?, terms: [String],
        alreadyHeard: (text: String, model: String)?, mode: PushToTalk.Mode, live: String?
    ) async {
        let startedAt = Date()
        let audioFile = AudioArchive.save(wav, at: startedAt)
        lastAudio = audioFile
        do {
            // Nil without a key: then nothing here may call Groq, and the words go in as heard.
            var client = try? GroqClient(apiKey: Keychain.groqAPIKey ?? "")
            client?.onRateLimit = { [weak self] limit in
                Task { @MainActor in self?.quota[limit.model] = limit }
            }
            // Already done locally while the user spoke, in which case the upload is skipped
            // entirely. An empty local result means falling back to Groq, which still holds the
            // whole recording, rather than losing the utterance.
            var heard: (text: String, model: String)
            if let alreadyHeard {
                heard = alreadyHeard
            } else if mode != .raw, TranscriptionEngine.current == .parakeet, let text = await parakeet(wav) {
                heard = (text, ParakeetTranscriber.modelName)
            } else if let client {
                heard = try await client.transcribe(wav: wav, language: language, vocabulary: vocabulary)
            } else {
                // On-device transcription gave nothing and there is no key to fall back on.
                throw GroqClient.Failure.missingAPIKey
            }
            // One pinned language is right for most utterances and wrong for the odd one in
            // another language, which the transcriber bends towards the pinned one. When the
            // text shows that, the same audio goes again in the other language, and the second
            // reading wins only if it comes back cleanly in that language.
            let firstReading = heard
            let stray = language.flatMap { FocusContext.strayLanguage(in: heard.text, pinned: $0) }
            var retry: String?
            if let client, let other = stray, SpokenLanguage.supported.contains(where: { $0.code == other }),
               let again = try? await client.transcribe(wav: wav, language: other, vocabulary: vocabulary) {
                retry = again.text
                if let name = Locale(identifier: "en_US").localizedString(forLanguageCode: other),
                   FocusContext.languageNames(of: again.text, above: 0.8) == [name] {
                    heard = (again.text, "\(again.model), again in \(name)")
                }
            }
            let transcript = heard.text
            guard !transcript.isEmpty else {
                phase = .idle
                return
            }
            if mode == .agent {
                phase = .idle
                let shot = await screenshotTask?.value
                startAgent(transcript, heardAt: startedAt, context: context, shot: shot)
                return
            }

            // A failed style pass must never eat the words: insert the raw transcript
            // instead, and say so rather than letting a broken pass look like a working one.
            // Scribe is the opposite: there the transcript is the instruction, so inserting it
            // would type "reply to this saying I am away" into the email. A failure there has
            // to stay a failure.
            var styled = transcript
            var styleModel: String?
            let skipsRewrite = mode == .raw || client == nil
                || (mode == .dictate && rule == "default" && !StyleRules.rewritesWithoutRule)
            if !skipsRewrite, let client {
                do {
                    let written = mode == .command
                        ? try await client.execute(instruction: transcript, context: context, vocabulary: terms)
                        : try await client.restyle(
                            transcript: transcript,
                            systemPrompt: prompt,
                            context: context,
                            vocabulary: terms
                        )
                    styled = written.text
                    styleModel = written.model
                    styleFailure = nil
                } catch {
                    guard mode != .command else {
                        // Not `styleFailure`: that banner says the rewrite is degrading, and
                        // here nothing was inserted at all.
                        phase = .failed(error.localizedDescription)
                        return
                    }
                    styleFailure = error.localizedDescription
                }
            }

            let method = TextInserter.insert(styled)
            // Not for Scribe: its answer is not a transcript of anything, so a later edit of it
            // says nothing about how a word was heard. Raw dictation still teaches, being the
            // closest thing there is to what the microphone actually heard.
            if mode != .command { CorrectionLearner.watch(inserted: styled) }
            lastInsertion = styled
            recent = Array(([styled] + recent.filter { $0 != styled }).prefix(5))
            UserDefaults.standard.set(recent, forKey: Self.recentKey)
            lastRun = RunReport(
                at: startedAt,
                appName: context?.appName ?? "unknown",
                bundleID: context?.bundleID ?? "unknown",
                url: context?.url,
                contextCharacters: context?.snippet?.count ?? 0,
                contextSource: (context?.source ?? .none).rawValue,
                focusedRole: context?.focusedRole,
                rule: mode == .command ? "scribe"
                    : mode == .raw ? "none, verbatim"
                    : skipsRewrite ? "\(rule), not rewritten" : rule,
                transcript: transcript,
                result: styled,
                insertion: method,
                transcriptionModel: heard.model,
                styleModel: styleModel,
                mode: mode,
                styleError: styleFailure,
                seconds: Date().timeIntervalSince(startedAt)
            )
            RunLog.append([
                "at": ISO8601DateFormatter().string(from: startedAt),
                "mode": "\(mode)",
                "app": context?.bundleID ?? "unknown",
                "pinned": language ?? "auto",
                "heard": firstReading.text,
                "heardBy": firstReading.model,
                "languages": FocusContext.languageNames(of: firstReading.text, above: 0.01),
                "stray": stray as Any,
                "retry": retry as Any,
                "transcript": transcript,
                "result": styled,
                "styleModel": styleModel as Any,
                "local": localStatus,
                "live": live as Any,
                "audioSeconds": Double(wav.count - 44) / 32_000,
                "audio": audioFile as Any,
                "seconds": Date().timeIntervalSince(startedAt),
            ])
            DictationStats.record(
                at: startedAt, app: context?.bundleID ?? "unknown", transcript: transcript,
                audioSeconds: Double(wav.count - 44) / 32_000, waitSeconds: Date().timeIntervalSince(startedAt)
            )
            phase = .idle
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    /// Parakeet's reading of the clip, or nil to fall back to Groq, which has the same
    /// recording. Verbatim never gets here: it stays on Groq for the same reason as above.
    private func parakeet(_ wav: Data) async -> String? {
        let began = Date()
        do {
            let text = try await ParakeetTranscriber.shared.transcribe(wav: wav)
            localStatus = text == nil
                ? "parakeet heard nothing"
                : String(format: "parakeet in %.2fs", Date().timeIntervalSince(began))
            return text
        } catch {
            localStatus = "parakeet failed: \(error.localizedDescription)"
            return nil
        }
    }

    /// Hands the words to `life agente --passi`, which owns the model, the account and the
    /// narrow tool list, and reads its steps live. Detta only carries the voice and shows
    /// where the agent is: keeping the agent in LifeOS means the same sentence works from the
    /// terminal, and Detta never learns about Claude.
    /// The LifeOS command the agent runs through. Only one Mac has it, so everywhere else the
    /// agent is hidden rather than failing on every ⌥⌘.
    static let lifeCommand = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/life")
    static var agentIsAvailable: Bool { FileManager.default.isExecutableFile(atPath: lifeCommand.path) }

    private func startAgent(_ sentence: String, heardAt: Date, context: FocusContext?, shot: ScreenShot.Shot?) {
        agent = .working(app: nil, label: "Working…")
        agentPoint = nil
        let process = Process()
        process.executableURL = Self.lifeCommand
        process.arguments = ["agente", "--passi", sentence]
        // Detta's Groq key lets simple commands skip Claude (about 2 s instead of 7); LifeOS
        // keeps no copy of its own, so it travels with the process, never on disk.
        var environment = ProcessInfo.processInfo.environment
        if let key = Keychain.groqAPIKey, !key.isEmpty { environment["GROQ_API_KEY"] = key }
        // What "this" refers to: the front app, its page and its text, and the screenshot.
        let seen: [String: String] = [
            "app": context?.appName ?? "", "url": context?.url ?? "", "testo": context?.material ?? "",
        ]
        if let data = try? JSONSerialization.data(withJSONObject: seen) {
            environment["DETTA_CONTESTO"] = String(decoding: data, as: UTF8.self)
        }
        if let shot {
            environment["DETTA_SCHERMO"] = shot.url.path
            environment["DETTA_SCHERMO_PX"] = "\(shot.width) \(shot.height)"
        }
        process.environment = environment
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice

        // Lines can arrive split across reads; only whole ones are parsed.
        var pending = ""
        out.fileHandleForReading.readabilityHandler = { [weak self] handle in
            pending += String(decoding: handle.availableData, as: UTF8.self)
            while let newline = pending.firstIndex(of: "\n") {
                let line = String(pending[..<newline])
                pending.removeSubrange(...newline)
                let fields = line.components(separatedBy: "\t")
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        switch fields.first {
                        case "PASSO" where fields.count == 3:
                            self?.agent = .working(app: fields[1].isEmpty ? nil : fields[1], label: fields[2])
                        case "FATTO" where fields.count >= 2:
                            self?.finishAgent(.done(fields[1...].joined(separator: " ")), sentence, heardAt)
                        case "RISPOSTA" where fields.count >= 2:
                            let answer = fields[1...].joined(separator: " ")
                            self?.speak(answer)
                            self?.finishAgent(.done(answer), sentence, heardAt)
                        case "PUNTA" where fields.count == 3:
                            if let shot, let fx = Double(fields[1]), let fy = Double(fields[2]) {
                                self?.agentPoint = ScreenShot.screenPoint(fx, fy, in: shot.frame)
                            }
                        default:
                            break
                        }
                    }
                }
            }
        }
        process.terminationHandler = { [weak self] finished in
            out.fileHandleForReading.readabilityHandler = nil
            guard finished.terminationStatus != 0 else { return }
            let message = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "⚠️  Agente: ", with: "")
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.finishAgent(.failed(message.isEmpty ? "Agent failed" : message), sentence, heardAt)
                }
            }
        }
        do {
            try process.run()
        } catch {
            finishAgent(.failed(error.localizedDescription), sentence, heardAt)
        }
    }

    private func finishAgent(_ end: AgentState, _ sentence: String, _ heardAt: Date) {
        agent = end
        let result: String
        switch end {
        case .done(let text), .failed(let text): result = text
        case .working: result = ""
        }
        RunLog.append([
            "at": ISO8601DateFormatter().string(from: heardAt),
            "mode": "agent",
            "transcript": sentence,
            "result": result,
            "ok": end != .failed(result),
            "seconds": Date().timeIntervalSince(heardAt),
        ])
        // Long enough to read a line, or to hear it and find the spot pointed at; then the
        // badge and the cursor go away.
        let linger: TimeInterval = agentPoint != nil || speech.isSpeaking ? 10 : 5
        DispatchQueue.main.asyncAfter(deadline: .now() + linger) { [weak self] in
            MainActor.assumeIsolated {
                if self?.agent == end {
                    self?.agent = nil
                    self?.agentPoint = nil
                }
            }
        }
    }

    /// Answers are spoken, as HeyClicky does: an opinion does not fit a three-line badge.
    /// The best Italian voice installed wins; a Premium one, if downloaded in System Settings ›
    /// Accessibility › Spoken Content, is picked up without any change here.
    private func speak(_ text: String) {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix("it") }
            .max { $0.quality.rawValue < $1.quality.rawValue }
        speech.speak(utterance)
    }

    struct RunReport {
        var at: Date
        var appName: String
        var bundleID: String
        var url: String?
        var contextCharacters: Int
        var contextSource: String
        var focusedRole: String?
        var rule: String
        var transcript: String
        var result: String
        var insertion: TextInserter.Method
        /// Which model actually answered. With a fallback chain these are not always the first
        /// choice, and quality differs between them, so the run has to say which one ran.
        var transcriptionModel: String
        var styleModel: String?
        /// Which of the three chords ran this.
        var mode: PushToTalk.Mode = .dictate
        var styleError: String?
        var seconds: TimeInterval
    }

    func clearError() {
        if case .failed = phase { phase = .idle }
    }
}
