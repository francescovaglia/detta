import AVFoundation
import AppKit
import ApplicationServices
import SwiftUI

struct SettingsPaneView: View {
    let pane: SettingsPane
    @ObservedObject var dictation: DictationController

    @ViewBuilder
    var body: some View {
        switch pane {
        case .general: GeneralSettings(dictation: dictation)
        case .prompts: PromptSettings(dictation: dictation)
        case .vocabulary: VocabularySettings()
        case .activity: ActivitySettings(dictation: dictation)
        case .stats: StatsSettings()
        }
    }
}

/// TextEditor is the one control on macOS with no bordered style of its own, so its chrome is
/// drawn here once rather than open-coded in every pane that needs a multi-line field.
private struct PromptBox: View {
    @Binding var text: String

    var body: some View {
        TextEditor(text: $text)
            .font(.body)
            .scrollContentBackground(.hidden)
            .padding(8)
            .background(Color(nsColor: .textBackgroundColor), in: .rect(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color(nsColor: .separatorColor)))
    }
}

// MARK: - Microphone test

/// A live meter in Settings, so "is this microphone actually recording" is a question the app
/// can answer instead of the user finding out from a dictation that comes back empty.
///
/// Worth its own capture session: the dictation path only runs while a key is held, and the
/// two failures that matter here (a device that hands out silence, a device that refuses to
/// open) both look exactly like a working one until something reads the samples.
@MainActor
private final class MicTester: ObservableObject {
    @Published private(set) var history: [Float] = []
    @Published private(set) var isRunning = false
    @Published private(set) var note: String?
    @Published private(set) var isSilent = false

    private var capture: AudioCapture?
    private var peak: Float = 0
    private var startedAt = Date()

    /// Two seconds of level samples at the 20 Hz the capture emits.
    private static let width = 40
    /// Below this the input is silence, not quiet speech. The built-in mic with the lid shut
    /// reads exactly zero; a quiet room on a real mic still moves.
    private static let floor: Float = 0.02
    /// Nobody needs the meter open longer than this, and an open mic is an orange dot.
    private static let limit: TimeInterval = 60

    func toggle() { isRunning ? stop() : start() }

    func start() {
        let capture = AudioCapture()
        capture.levelHandler = { [weak self] level in
            guard let self else { return }
            self.peak = max(self.peak, level)
            self.history.append(level)
            if self.history.count > Self.width { self.history.removeFirst(self.history.count - Self.width) }
        }
        do {
            try capture.start()
        } catch {
            note = error.localizedDescription
            isSilent = true
            return
        }
        self.capture = capture
        peak = 0
        history = []
        startedAt = Date()
        isRunning = true
        isSilent = false
        note = "Say something. The bars should move."
    }

    func stop() {
        capture?.stop(minimumDuration: .infinity)
        capture = nil
        isRunning = false
        history = []
        note = nil
        isSilent = false
    }

    /// Driven by the pane's existing one-second poll rather than a timer of its own.
    func tick() {
        guard isRunning else { return }
        if Date().timeIntervalSince(startedAt) > Self.limit { stop(); return }
        guard Date().timeIntervalSince(startedAt) > 2 else { return }
        isSilent = peak < Self.floor
        if !isSilent {
            note = "Hearing you."
            return
        }
        note = AudioDevice.selected?.isBuiltIn == true && AudioDevice.isLidClosed
            ? "Nothing at all. The lid is closed, so macOS has switched the built-in mic off: pick another one."
            : "Nothing at all. This microphone is open but sending silence."
    }
}

/// The last two seconds of input level, oldest on the left. History rather than one animated
/// bar, because a waveform that scrolls is the thing that reads as "it is listening".
private struct MicMeter: View {
    let history: [Float]
    let isRunning: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 2) {
            ForEach(0..<40, id: \.self) { index in
                Capsule()
                    .fill(color(at: index))
                    .frame(width: 3, height: height(at: index))
            }
        }
        .frame(height: 26, alignment: .center)
    }

    private func level(at index: Int) -> Float {
        // Right-aligned: the newest sample is always the rightmost bar.
        let offset = index - (40 - history.count)
        return offset >= 0 ? history[offset] : 0
    }

    private func height(at index: Int) -> CGFloat {
        CGFloat(3 + min(1, level(at: index) * 1.6) * 23)
    }

    private func color(at index: Int) -> Color {
        guard isRunning else { return Color(nsColor: .quaternaryLabelColor) }
        return level(at: index) > 0 ? Color.accentColor : Color(nsColor: .tertiaryLabelColor)
    }
}

// MARK: - General

private struct GeneralSettings: View {
    @ObservedObject var dictation: DictationController

    @State private var apiKey = Keychain.groqAPIKey ?? ""
    @State private var elevenLabsKey = Keychain.elevenLabsAPIKey ?? ""
    @State private var soundEnabled = Feedback.isEnabled
    @State private var rewritesWithoutRule = StyleRules.rewritesWithoutRule
    @State private var agentCursor = AgentCursor.isEnabled
    @State private var startSound = Feedback.startSound
    @State private var stopSound = Feedback.stopSound
    @State private var learnedSound = Feedback.learnedSound
    @State private var engine = TranscriptionEngine.current
    @State private var volume = Feedback.volume
    @State private var microphoneGranted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    @State private var accessibilityGranted = AXIsProcessTrusted()
    @State private var inputDevice = AudioDevice.selectedUID
    @State private var inputs = AudioDevice.inputs
    @StateObject private var tester = MicTester()

    /// Both permissions are granted outside the app and nothing notifies us, so poll while
    /// this pane is on screen. Stops with the window.
    private let poll = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        Form {
            Section {
                SecureField("Groq API Key", text: $apiKey, prompt: Text("gsk_…"))
                    .onChange(of: apiKey) { _, new in
                        Keychain.groqAPIKey = new.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
            } header: {
                Text("Groq")
            } footer: {
                Text("Optional. Without it Detta still dictates: this Mac transcribes and the words go in as heard. With it you get the rewrite pass, Scribe, and Groq as the fallback transcriber.")
            }

            Section {
                SecureField("ElevenLabs API Key", text: $elevenLabsKey, prompt: Text("sk_…"))
                    .onChange(of: elevenLabsKey) { _, new in
                        Keychain.elevenLabsAPIKey = new.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
            } header: {
                Text("ElevenLabs")
            } footer: {
                Text("Optional. Used when Transcribe is set to ElevenLabs Scribe, live; a Speech to Text only key is enough.")
            }

            Section {
                Picker("Transcribe", selection: $engine) {
                    ForEach(TranscriptionEngine.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }
                .onChange(of: engine) { _, new in
                    TranscriptionEngine.current = new
                    // Loaded now, not on the next dictation: the first load is a download.
                    Task {
                        if new == .parakeet {
                            try? await ParakeetTranscriber.shared.prepare()
                        } else {
                            await ParakeetTranscriber.shared.unload()
                        }
                    }
                }
                Picker("Spoken Language", selection: $dictation.language) {
                    ForEach(SpokenLanguage.supported) { language in
                        Text(language.name).tag(language.code)
                    }
                    Divider()
                    Text("Detect automatically").tag("")
                }
                Toggle("Rewrite in apps without their own rule", isOn: $rewritesWithoutRule)
                    .onChange(of: rewritesWithoutRule) { _, new in StyleRules.rewritesWithoutRule = new }
            } header: {
                Text("Transcription")
            } footer: {
                Text(engine == .parakeet
                     ? "Parakeet transcribes on this Mac once you let go of the key: 0.06s per dictation against 0.46s for Groq on 44 real ones, about as accurate. Numbers and codes it writes as words come back as digits (D28, P1, 2025). Your vocabulary is not used, it made Parakeet worse. The first time it downloads about 600 MB. Verbatim stays on Groq, and if Parakeet fails Groq transcribes instead."
                     : engine == .elevenLabs
                     ? "ElevenLabs Scribe transcribes while you speak, so letting go of the key waits only for the last tenth of a second: 0.16-0.25s on real dictations, against 0.38s for Groq, with better punctuation. Your vocabulary goes with it. It needs the ElevenLabs key in the Keychain (io.tild.detta, elevenlabs-api-key) and costs about $0.22 an hour of speech. If it fails, Groq transcribes instead."
                     : engine == .onDevice
                     ? "This Mac transcribes while you speak, so letting go of the key costs only the tail: measured 0.13s against 0.28s for Groq's fastest Whisper on the same clip, and 0.39s against 1.40s on a long one. It works offline and uses no quota. Groq still does the rewrite. If a language is set to detect automatically, or its model is missing, Groq transcribes instead."
                     : "Every dictation is uploaded and transcribed after you let go of the key, which is the slower path. Pick this if you find the on-device transcription less accurate on your voice.")
                + Text("\n\nWith the rewrite off, apps that have no rule of their own get Whisper's text as it is, one round trip instead of two: the fastest dictation there is. Apps with a rule (Mail, Slack, the terminal) are always rewritten.")
                + Text("\n\nA pinned language bends speech in another language towards it: English came out half Italian. Detecting automatically handles Italian and English in the same sentence, at the risk of a very short clip being taken for another language, and it always transcribes on Groq.")
            }

            Section {
                Picker("Microphone", selection: $inputDevice) {
                    Text(automaticLabel).tag("")
                    Divider()
                    ForEach(inputs) { device in
                        Text(deviceLabel(device)).tag(device.uid)
                    }
                }
                .onChange(of: inputDevice) { _, new in
                    AudioDevice.selectedUID = new
                    // The meter is showing the old device otherwise, which is worse than nothing.
                    if tester.isRunning { tester.stop() }
                }

                LabeledContent("Test") {
                    HStack(spacing: 14) {
                        MicMeter(history: tester.history, isRunning: tester.isRunning)
                        Button(tester.isRunning ? "Stop" : "Listen") { tester.toggle() }
                    }
                }
                if let note = tester.note {
                    Text(note)
                        .font(.callout)
                        .foregroundStyle(tester.isSilent ? Color.orange : Color.secondary)
                }
            } header: {
                Text("Microphone")
            } footer: {
                Text("Recording through Bluetooth headphones switches them into headset mode, which wrecks whatever is playing for as long as the mic is open and costs time to negotiate at both ends. Automatic avoids that by falling back to a wired mic when the system default is Bluetooth. A chosen device that is not connected falls back the same way.")
            }

            Section {
                Toggle("Play a sound on start and stop", isOn: $soundEnabled)
                    .onChange(of: soundEnabled) { _, new in Feedback.isEnabled = new }
                soundPicker("Start", selection: $startSound) { Feedback.startSound = $0 }
                soundPicker("Stop", selection: $stopSound) { Feedback.stopSound = $0 }
                soundPicker("Learned a word", selection: $learnedSound) { Feedback.learnedSound = $0 }
                LabeledContent("Volume") {
                    Slider(value: $volume, in: 0...1) { Text("Volume") }
                        .labelsHidden()
                        .frame(width: 180)
                        .onChange(of: volume) { _, new in
                            Feedback.volume = new
                            Feedback.play(startSound, force: true)
                        }
                }
            } header: {
                Text("Sound")
            } footer: {
                Text("Anything dropped in ~/Library/Sounds shows up here.")
            }

            Section {
                ShortcutList()
                LabeledContent("Verbatim, no rewrite") { Text("add ⌘").monospaced() }
                LabeledContent("Scribe") { Text("add ⌥").monospaced() }
                if DictationController.agentIsAvailable {
                    LabeledContent("Agent") { Text("add ⌥⌘").monospaced() }
                }
                LabeledContent("Hands free") { Text("tap, or add ⇧").monospaced() }
                LabeledContent("Discard while speaking") { Text("esc").monospaced() }
                if DictationController.agentIsAvailable {
                    Toggle("Show the agent's cursor", isOn: $agentCursor)
                        .onChange(of: agentCursor) { _, new in AgentCursor.isEnabled = new }
                }
            } header: {
                Text("Shortcuts")
            } footer: {
                Text("Hold a shortcut to talk, or tap it to keep recording until you press it again. Fn waits a third of a second before it starts, so Fn with an arrow, Backspace or a function key still works as before.\n\nVerbatim skips the rewrite and types what Whisper heard. It always transcribes on Groq, whatever the engine above is set to: with no rewrite behind it there is nothing to tidy a rougher transcript, so that round trip buys accuracy rather than speed. It is the right one for a shell command, a search field, or anywhere the exact words matter more than the punctuation.\n\nHands free latches: press once to start, once more to stop, so a long dictation needs no held key. macOS may claim ⌃Space for switching input sources, and Fn for emoji or dictation; turn those off in Keyboard › Shortcuts › Input Sources and Keyboard › Press 🌐 key to, if nothing happens.\n\nScribe does not type what you say. It reads the screen, carries out what you asked (\"reply to this saying I am away until Monday\") and types the answer, in the language of what it is answering. Select text first and the answer replaces the selection. If it cannot reach the model nothing is typed at all, because the alternative would be your instruction landing in the email." + (DictationController.agentIsAvailable ? Self.agentHelp : ""))
            }

            Section("Permissions") {
                PermissionRow(title: "Microphone", granted: microphoneGranted, pane: "Privacy_Microphone")
                PermissionRow(title: "Accessibility", granted: accessibilityGranted, pane: "Privacy_Accessibility")
            }
        }
        .formStyle(.grouped)
        .onReceive(poll) { _ in
            tester.tick()
            microphoneGranted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
            accessibilityGranted = AXIsProcessTrusted()
            // Headphones connect and disconnect while this pane is open; ride the permission
            // poll rather than add a second listener for it.
            let current = AudioDevice.inputs
            if current != inputs { inputs = current }
        }
        // Three ways the meter must let go of the microphone: leaving the pane, closing the
        // window (which does not unload the view), and a dictation starting behind it.
        .onDisappear { tester.stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { _ in
            tester.stop()
        }
        .onChange(of: dictation.phase) { _, phase in
            if phase == .recording { tester.stop() }
        }
    }

    /// The built-in mic is worth naming as dead rather than leaving it to be chosen and
    /// silently record nothing: with the lid shut macOS turns it off but still lists it.
    private func deviceLabel(_ device: AudioDevice.Input) -> String {
        if device.isBuiltIn, AudioDevice.isLidClosed { return "\(device.name) (off, lid closed)" }
        return device.isBluetooth ? "\(device.name) (Bluetooth)" : device.name
    }

    /// Automatic is only interesting if it says which mic it lands on.
    private var automaticLabel: String {
        guard let resolved = AudioDevice.automatic(among: inputs) ?? AudioDevice.defaultInput,
              let device = inputs.first(where: { $0.id == resolved })
        else { return "Automatic" }
        return "Automatic (\(device.name))"
    }

    private static let agentHelp = "\n\nAgent types nothing either: it hands what you said to `life agente`, which acts on the Mac (\"put on Coldplay, then look for coffee on Amazon\") with Spotify, open and AppleScript, and the badge shows each step and then its one-line answer. It runs beside dictation: once it has heard you the shortcut is free, so you can keep dictating while it works. Its cursor, a glowing blue triangle, flies to the window it is working in. It never sends, buys or deletes."

    private func soundPicker(_ title: String, selection: Binding<String>, onPick: @escaping (String) -> Void) -> some View {
        Picker(title, selection: selection) {
            ForEach(Feedback.available, id: \.self) { Text($0).tag($0) }
        }
        .onChange(of: selection.wrappedValue) { _, new in
            onPick(new)
            Feedback.play(new, force: true)
        }
    }

}

/// The shortcuts that start a dictation, each removable, plus a recorder for a new one.
private struct ShortcutList: View {
    @State private var shortcuts = Shortcut.saved
    @State private var isRecording = false
    @State private var monitor: Any?
    @State private var hint: String?

    var body: some View {
        ForEach(shortcuts) { shortcut in
            LabeledContent("Dictate") {
                HStack {
                    Text(shortcut.label).monospaced()
                    Button {
                        shortcuts.removeAll { $0 == shortcut }
                        Shortcut.saved = shortcuts
                    } label: { Image(systemName: "minus.circle") }
                    .buttonStyle(.borderless)
                    .help("Remove this shortcut")
                    // The last one stays: without it nothing starts a dictation.
                    .disabled(shortcuts.count == 1)
                }
            }
        }
        LabeledContent(isRecording ? "Press the keys, or fn alone" : "Add a shortcut") {
            HStack {
                if let hint { Text(hint).foregroundStyle(.secondary) }
                Button(isRecording ? "Cancel" : "Record") { isRecording ? stopRecording() : startRecording() }
            }
        }
        .onDisappear { stopRecording() }
    }

    private func startRecording() {
        hint = nil
        isRecording = true
        PushToTalk.isSuspended = true
        var fnAlone = false
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { event in
            let code = CGKeyCode(event.keyCode)
            let modifiers = CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue)).intersection(Shortcut.modifierMask)
            if event.type == .flagsChanged {
                guard code == Shortcut.fnKeyCode else { return event }
                if event.modifierFlags.contains(.function) {
                    fnAlone = true
                } else if fnAlone {
                    add(.fn)
                }
                return nil
            }
            fnAlone = false
            if code == PushToTalk.cancelKeyCode { stopRecording(); return nil }
            guard Shortcut.isAcceptable(code: code, modifiers: modifiers) else {
                hint = "Add ⌃, ⌥ or ⌘"
                return nil
            }
            let name = Self.keyName(code: code, event: event)
            add(Shortcut(keyCode: code, modifiers: modifiers, keyName: name))
            return nil
        }
    }

    private func add(_ shortcut: Shortcut) {
        if !shortcuts.contains(shortcut) {
            shortcuts.append(shortcut)
            Shortcut.saved = shortcuts
        }
        stopRecording()
    }

    private func stopRecording() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        isRecording = false
        PushToTalk.isSuspended = false
    }

    private static func keyName(code: CGKeyCode, event: NSEvent) -> String {
        let named: [CGKeyCode: String] = [49: "Space", 36: "Return", 48: "Tab", 51: "Delete", 123: "←", 124: "→", 125: "↓", 126: "↑"]
        if let name = named[code] { return name }
        if let index = Shortcut.functionKeyOrder.firstIndex(of: code) { return "F\(index + 1)" }
        return (event.charactersIgnoringModifiers ?? "?").uppercased()
    }
}

private struct PermissionRow: View {
    let title: String
    let granted: Bool
    let pane: String

    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 8) {
                Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                    .foregroundStyle(granted ? Color.green : Color.orange)
                    .imageScale(.large)
                Text(granted ? "Granted" : "Not granted")
                    .foregroundStyle(.secondary)
                if !granted {
                    Button("Open Settings…") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
                    }
                }
            }
        }
    }
}

// MARK: - Activity

private struct ActivitySettings: View {
    @ObservedObject var dictation: DictationController

    /// Orange when a fallback ran, because the models are not interchangeable: qwen3.8-27b is
    /// the fastest of them but misses terms the other two get right.
    private func isFirstChoice(_ run: DictationController.RunReport) -> Bool {
        // "on this Mac" is the intended path, not a fallback, so it must not read as a warning.
        // Verbatim is pinned to Groq, so the on-device engine is not the expected answer there.
        let expected: String? = TranscriptionEngine.current == .elevenLabs ? LiveScribe.modelName
            : run.mode == .raw ? GroqClient.transcriptionModels.first
            : TranscriptionEngine.current == .onDevice ? "on this Mac"
            : TranscriptionEngine.current == .parakeet ? ParakeetTranscriber.modelName
            : GroqClient.transcriptionModels.first
        guard run.transcriptionModel == expected else { return false }
        guard let style = run.styleModel else { return true } // no style pass ran at all
        return style == (run.mode == .command ? GroqClient.commandModels.first : GroqClient.styleModels.first)
    }

    private func runTitle(_ run: DictationController.RunReport) -> String {
        switch run.mode {
        case .dictate: return "Last dictation"
        case .raw: return "Last verbatim dictation"
        case .command: return "Last Scribe run"
        case .agent: return "Last agent run"
        }
    }

    private func stylePass(_ run: DictationController.RunReport) -> String {
        if let error = run.styleError { return error }
        return run.mode == .raw ? "skipped, verbatim" : "applied"
    }

    private func modelSummary(_ run: DictationController.RunReport) -> String {
        guard let style = run.styleModel else { return run.transcriptionModel }
        return "\(run.transcriptionModel)\n\(style)"
    }

    private func contextSummary(_ run: DictationController.RunReport) -> String {
        guard run.contextCharacters > 0 else { return "nothing (\(run.contextSource))" }
        return "\(run.contextCharacters) characters · \(run.contextSource)"
    }

    var body: some View {
        if dictation.lastRun == nil && dictation.quota.isEmpty && dictation.lastLearning == nil {
            ContentUnavailableView(
                "No dictation yet",
                systemImage: "waveform",
                description: Text("Hold ⌃Space somewhere and the details land here.")
            )
        } else {
            Form {
                if let run = dictation.lastRun {
                    Section {
                        LabeledContent("App") { Text("\(run.appName)  ·  \(run.bundleID)").textSelection(.enabled) }
                        if let url = run.url {
                            LabeledContent("Page") { Text(url).lineLimit(1).truncationMode(.middle).textSelection(.enabled) }
                        }
                        LabeledContent("Context read") {
                            Text(contextSummary(run))
                                .foregroundStyle(run.contextCharacters > 0 ? Color.primary : Color.secondary)
                                .multilineTextAlignment(.trailing)
                        }
                        LabeledContent("Focused element") {
                            Text(run.focusedRole ?? "none, the app exposes no focus")
                                .foregroundStyle(run.focusedRole == nil ? Color.orange : Color.primary)
                        }
                        LabeledContent(run.mode == .command ? "Instruction" : "Style rule") {
                            Text(run.mode == .command ? run.transcript : run.rule)
                                .multilineTextAlignment(.trailing)
                                .textSelection(.enabled)
                        }
                        LabeledContent(run.mode == .command ? "Wrote the answer" : "Style pass") {
                            Text(stylePass(run))
                                .foregroundStyle(run.styleError == nil ? Color.primary : Color.orange)
                                .multilineTextAlignment(.trailing)
                        }
                        LabeledContent("Models") {
                            Text(modelSummary(run))
                                .foregroundStyle(isFirstChoice(run) ? Color.primary : Color.orange)
                                .multilineTextAlignment(.trailing)
                        }
                        LabeledContent("Inserted via") { Text(run.insertion.rawValue) }
                        LabeledContent("Round trip") { Text(String(format: "%.1f s", run.seconds)) }
                    } header: {
                        Text(runTitle(run))
                    } footer: {
                        Text("A \"Focused element\" of none means the app never told macOS what has keyboard focus, so there is nothing to read and nothing to write into: only the clipboard path works there.")
                    }

                    Section("Heard") {
                        Text(run.transcript).textSelection(.enabled).font(.callout)
                    }
                    Section("Inserted") {
                        Text(run.result).textSelection(.enabled).font(.callout)
                    }
                }

                if let learning = dictation.lastLearning {
                    Section {
                        LabeledContent("Read") { Text(learning.trigger) }
                        if learning.outcomes.isEmpty {
                            Text(learning.observed == nil
                                 ? "Nothing to compare: the field was gone by the time it looked."
                                 : "You left the text alone, so there was nothing to learn from.")
                                .foregroundStyle(.secondary)
                                .font(.callout)
                        } else {
                            ForEach(learning.outcomes) { outcome in
                                LabeledContent {
                                    Text(outcome.verdict)
                                        .foregroundStyle(outcome.learned ? Color.green : Color.secondary)
                                        .multilineTextAlignment(.trailing)
                                } label: {
                                    Text("\(outcome.heard)  →  \(outcome.corrected)")
                                        .font(.callout)
                                        .textSelection(.enabled)
                                }
                            }
                        }
                    } header: {
                        Text("Learning")
                    } footer: {
                        Text("Every word you swapped after the last dictation, and whether it went into the vocabulary. Runs about 20 seconds after you stop, or the moment you press Return.")
                    }
                }

                if !dictation.quota.isEmpty {
                    Section {
                        ForEach(dictation.quota.keys.sorted(), id: \.self) { model in
                            if let limit = dictation.quota[model] {
                                QuotaRow(limit: limit)
                            }
                        }
                    } header: {
                        Text("Groq quota")
                    } footer: {
                        Text("Reported by Groq on the last call to each model, not a live poll.")
                    }
                }
            }
            .formStyle(.grouped)
        }
    }
}

private struct QuotaRow: View {
    let limit: GroqClient.RateLimit

    var body: some View {
        LabeledContent(limit.model) {
            VStack(alignment: .trailing, spacing: 2) {
                Text(line(limit.requestsRemaining, limit.requestsLimit, limit.requestsReset, unit: "requests"))
                Text(line(limit.tokensRemaining, limit.tokensLimit, limit.tokensReset, unit: "tokens"))
                    .foregroundStyle(.secondary)
            }
            .font(.callout)
        }
    }

    private func line(_ remaining: String?, _ total: String?, _ reset: String?, unit: String) -> String {
        guard let remaining else { return "\(unit): unknown" }
        var text = total.map { "\(remaining) / \($0) \(unit) left" } ?? "\(remaining) \(unit) left"
        if let reset { text += " · resets in \(reset)" }
        return text
    }
}

// MARK: - Vocabulary

private struct VocabularySettings: View {
    @State private var text = Vocabulary.terms.joined(separator: "\n")
    @State private var learns = CorrectionLearner.isEnabled

    var body: some View {
        Form {
            Section {
                Toggle("Learn from my corrections", isOn: $learns)
                    .onChange(of: learns) { _, new in CorrectionLearner.isEnabled = new }
            } footer: {
                Text("When you fix a word Detta got wrong, the spelling you typed is added to the list below. Only near misses of the same word count, so rewriting a sentence teaches it nothing.")
            }

            Section {
                PromptBox(text: $text)
                    .frame(minHeight: 220)
                    .onChange(of: text) { _, new in
                        Vocabulary.terms = new.components(separatedBy: .newlines)
                    }
                    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                        // The learner writes the file behind this editor's back.
                        let stored = Vocabulary.terms.joined(separator: "\n")
                        if stored != text { text = stored }
                    }
            } header: {
                Text("Terms")
            } footer: {
                VStack(alignment: .leading, spacing: 10) {
                    Text("One term per line: names, products, jargon Whisper keeps mangling. They are sent as a hint to the transcription and repeated to the rewrite, so the spelling survives.")
                    HStack {
                        Text(budgetLabel).foregroundStyle(overBudget ? Color.orange : Color.secondary)
                        Spacer()
                        Button("Reveal File…") {
                            NSWorkspace.shared.activateFileViewerSelecting([Vocabulary.fileURL])
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private var used: Int { Vocabulary.promptHint?.count ?? 0 }
    private var overBudget: Bool { used >= Vocabulary.maxPromptCharacters }
    private var budgetLabel: String {
        overBudget
            ? "Past \(Vocabulary.maxPromptCharacters) characters: the terms below the cut are not sent."
            : "\(used) of \(Vocabulary.maxPromptCharacters) characters used."
    }
}

// MARK: - Prompts

/// What the sidebar has selected. The fallback is a real row rather than "nothing selected":
/// a list whose most important entry is its own empty state reads as a bug.
private enum RuleSelection: Hashable {
    case fallback
    case app(String)
    case web(String)
}

private struct PromptSettings: View {
    @ObservedObject var dictation: DictationController

    @State private var selection: RuleSelection = .fallback

    var body: some View {
        HStack(spacing: 0) {
            sidebar.frame(width: 260)
            Divider()
            detail
        }
    }

    // MARK: Sidebar

    private var sidebar: some View {
        VStack(spacing: 0) {
            List(selection: $selection) {
                RuleRow(icon: .symbol("text.alignleft"), title: "Default", subtitle: "Everything else")
                    .tag(RuleSelection.fallback)

                if !installedApps.isEmpty {
                    Section("Apps") {
                        ForEach(installedApps, id: \.self) { key in
                            RuleRow(
                                icon: AppDirectory.icon(for: key).map(RuleIcon.image) ?? .symbol("questionmark.app.dashed"),
                                title: AppDirectory.name(for: key),
                                subtitle: key
                            )
                            .tag(RuleSelection.app(key))
                        }
                    }
                }

                // The built-in rules cover apps this Mac may not have. Kept, because they cost
                // nothing and start working the day the app is installed, but out of the way:
                // a row showing a raw bundle identifier is the plist look worth avoiding.
                if !missingApps.isEmpty {
                    Section("Not on this Mac") {
                        ForEach(missingApps, id: \.self) { key in
                            RuleRow(icon: .symbol("questionmark.app.dashed"), title: key, subtitle: "Not installed")
                                .foregroundStyle(.secondary)
                                .tag(RuleSelection.app(key))
                        }
                    }
                }

                if !webKeys.isEmpty {
                    Section("Web Pages") {
                        ForEach(webKeys, id: \.self) { key in
                            RuleRow(icon: .symbol("globe"), title: key, subtitle: "Page URL contains")
                                .tag(RuleSelection.web(key))
                        }
                    }
                }
            }
            .listStyle(.inset)

            Divider()
            actionBar
        }
    }

    private var actionBar: some View {
        HStack(spacing: 4) {
            Menu {
                Button("Choose App…") { addApp() }
                Button("Add Web Page…") { addWebPage() }
            } label: {
                Image(systemName: "plus")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 22)
            .help("Add a rule")

            Button { removeSelected() } label: { Image(systemName: "minus") }
                .buttonStyle(.borderless)
                .disabled(selection == .fallback)
                .help("Remove the selected rule")

            Spacer()

            Menu {
                Button("Reveal Configuration File…") {
                    NSWorkspace.shared.activateFileViewerSelecting([StyleRules.configurationURL])
                }
                Divider()
                Button("Restore Defaults") {
                    dictation.rules = .builtIn
                    selection = .fallback
                }
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 22)
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
    }

    // MARK: Detail

    private var detail: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            PromptBox(text: promptBinding)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private var header: some View {
        switch selection {
        case .fallback:
            RuleHeader(icon: .symbol("text.alignleft"), title: "Default") {
                Text("Used when no rule matches the frontmost app.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        case .app(let bundleID):
            RuleHeader(
                icon: AppDirectory.icon(for: bundleID).map(RuleIcon.image) ?? .symbol("questionmark.app.dashed"),
                title: AppDirectory.name(for: bundleID)
            ) {
                Text(bundleID)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        case .web(let fragment):
            RuleHeader(icon: .symbol("globe"), title: nil) {
                VStack(alignment: .leading, spacing: 4) {
                    TextField("example.com", text: webKeyBinding(fragment))
                        .textFieldStyle(.roundedBorder)
                    Text("Matches when the page URL contains this text. The longest match wins.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: Rule plumbing

    /// Sorted the way they read, by app name, not by the identifier behind it.
    private var appKeys: [String] {
        dictation.rules.byBundleID.keys.sorted {
            AppDirectory.name(for: $0).localizedStandardCompare(AppDirectory.name(for: $1)) == .orderedAscending
        }
    }

    private var installedApps: [String] { appKeys.filter(AppDirectory.isInstalled) }
    private var missingApps: [String] { appKeys.filter { !AppDirectory.isInstalled($0) } }

    private var webKeys: [String] { dictation.rules.byURLFragment.keys.sorted() }

    private var promptBinding: Binding<String> {
        switch selection {
        case .fallback: return $dictation.rules.fallback
        case .app(let key): return prompt(in: \.byBundleID, for: key)
        case .web(let key): return prompt(in: \.byURLFragment, for: key)
        }
    }

    private func prompt(in table: WritableKeyPath<StyleRules, [String: String]>, for key: String) -> Binding<String> {
        Binding(
            get: { dictation.rules[keyPath: table][key] ?? "" },
            set: { dictation.rules[keyPath: table][key] = $0 }
        )
    }

    private func webKeyBinding(_ key: String) -> Binding<String> {
        Binding(
            get: { key },
            set: { renamed in
                let trimmed = renamed.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty, trimmed != key else { return }
                dictation.rules.byURLFragment[trimmed] = dictation.rules.byURLFragment.removeValue(forKey: key)
                selection = .web(trimmed)
            }
        )
    }

    private func addApp() {
        guard let bundleID = AppDirectory.chooseApplication() else { return }
        if dictation.rules.byBundleID[bundleID] == nil {
            dictation.rules.byBundleID[bundleID] = dictation.rules.fallback
        }
        selection = .app(bundleID)
    }

    private func addWebPage() {
        var key = "example.com"
        var suffix = 2
        while dictation.rules.byURLFragment[key] != nil {
            key = "example-\(suffix).com"
            suffix += 1
        }
        dictation.rules.byURLFragment[key] = dictation.rules.fallback
        selection = .web(key)
    }

    private func removeSelected() {
        switch selection {
        case .fallback: return
        case .app(let key): dictation.rules.byBundleID.removeValue(forKey: key)
        case .web(let key): dictation.rules.byURLFragment.removeValue(forKey: key)
        }
        selection = .fallback
    }
}

// MARK: - Rule rows

private enum RuleIcon {
    case image(NSImage)
    case symbol(String)
}

private struct RuleIconView: View {
    let icon: RuleIcon
    let size: CGFloat

    var body: some View {
        switch icon {
        case .image(let image):
            Image(nsImage: image)
                .resizable()
                .frame(width: size, height: size)
        case .symbol(let name):
            Image(systemName: name)
                .resizable()
                .scaledToFit()
                .foregroundStyle(.secondary)
                .frame(width: size * 0.8, height: size * 0.8)
                .frame(width: size, height: size)
        }
    }
}

private struct RuleRow: View {
    let icon: RuleIcon
    let title: String
    let subtitle: String

    var body: some View {
        HStack(spacing: 8) {
            RuleIconView(icon: icon, size: 20)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).lineLimit(1)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(.vertical, 3)
    }
}

private struct RuleHeader<Detail: View>: View {
    let icon: RuleIcon
    let title: String?
    @ViewBuilder var detail: Detail

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            RuleIconView(icon: icon, size: 40)
            VStack(alignment: .leading, spacing: 3) {
                if let title {
                    Text(title).font(.title3).fontWeight(.semibold)
                }
                detail
            }
        }
    }
}
