import Foundation

/// Per-app cleanup instructions. A rule is picked by URL fragment first (one browser hosts
/// Gmail and a terminal emulator alike), then by bundle identifier, then the fallback.
struct StyleRules: Codable, Equatable {
    var fallback: String
    var byBundleID: [String: String]
    var byURLFragment: [String: String]

    func prompt(for context: FocusContext?) -> String {
        match(for: context).prompt
    }

    /// Same lookup, but it also says which rule won. The label is what Settings shows so a
    /// missed match is visible instead of silently falling back.
    func match(for context: FocusContext?) -> (label: String, prompt: String) {
        guard let context else { return ("default", fallback) }

        if let url = context.url?.lowercased() {
            let hit = byURLFragment
                .filter { url.contains($0.key.lowercased()) }
                .max { $0.key.count < $1.key.count } // most specific fragment wins
            if let hit { return ("URL · \(hit.key)", hit.value) }
        }
        if let prompt = byBundleID[context.bundleID] {
            return ("app · \(context.bundleID)", prompt)
        }
        return ("default", fallback)
    }

    /// Whether apps with no rule of their own get the rewrite too. Off by default: there the
    /// fallback only fixes punctuation, which Whisper already writes, and the extra round trip
    /// was most of what made Detta feel slower than a single Whisper call (0.59-0.97s against
    /// about 0.3s, 2026-10-09).
    static var rewritesWithoutRule: Bool {
        get { UserDefaults.standard.bool(forKey: "rewriteWithoutRule") }
        set { UserDefaults.standard.set(newValue, forKey: "rewriteWithoutRule") }
    }

    static let builtIn = StyleRules(
        fallback: """
        Fix punctuation, capitalisation and obvious mishearings, and remove filler words (uh, \
        um, ehm, you know). Keep the speaker's own words in the order they said them: do not \
        rephrase or reorder, even where another order would read better. Keep the speaker's \
        exact meaning and language. Do not summarise, answer, or add anything.
        """,
        byBundleID: [
            "com.apple.mail": "Write it as a professional email body: concise, correct greeting and sign-off, no filler.",
            "com.microsoft.Outlook": "Write it as a professional email body: concise, correct greeting and sign-off, no filler.",
            "com.readdle.smartemail-Mac": "Write it as a professional email body: concise, correct greeting and sign-off, no filler.",
            "com.tinyspeck.slackmacgap": "Casual chat message. Short, direct, lowercase is fine. No greeting, no sign-off.",
            "ru.keepcoder.Telegram": "Casual chat message. Short, direct, lowercase is fine. No greeting, no sign-off.",
            "net.whatsapp.WhatsApp": "Casual chat message. Short, direct, lowercase is fine. No greeting, no sign-off.",
            "com.hnc.Discord": "Casual chat message. Short, direct, lowercase is fine. No greeting, no sign-off.",
            "com.apple.Terminal": "Output a shell command only. No prose, no explanation, no trailing punctuation, no code fences.",
            "com.mitchellh.ghostty": "Output a shell command only. No prose, no explanation, no trailing punctuation, no code fences.",
            "com.googlecode.iterm2": "Output a shell command only. No prose, no explanation, no trailing punctuation, no code fences.",
            "dev.warp.Warp-Stable": "Output a shell command only. No prose, no explanation, no trailing punctuation, no code fences.",
            "com.apple.dt.Xcode": "Source code or a code comment. Keep identifiers verbatim, no prose around it.",
            "com.microsoft.VSCode": "Source code or a code comment. Keep identifiers verbatim, no prose around it.",
            "com.apple.Notes": "Clean prose for a personal note. Keep it literal: fix punctuation only, same words in the same order.",
        ],
        byURLFragment: [
            "mail.google.com": "Write it as a professional email body: concise, correct greeting and sign-off, no filler.",
            "outlook.office.com": "Write it as a professional email body: concise, correct greeting and sign-off, no filler.",
            "app.slack.com": "Casual chat message. Short, direct, lowercase is fine. No greeting, no sign-off.",
            "web.whatsapp.com": "Casual chat message. Short, direct, lowercase is fine. No greeting, no sign-off.",
            "github.com": "Developer prose for an issue or pull request. Precise, no filler, keep code identifiers verbatim.",
            "linkedin.com": "Professional but human. Short sentences, no corporate filler, no hashtags unless dictated.",
        ]
    )

    // MARK: - Persistence

    private static let fileURL = AppSupport.file("style-rules.json")

    static func load() -> StyleRules {
        guard let data = try? Data(contentsOf: fileURL),
              let rules = try? JSONDecoder().decode(StyleRules.self, from: data) else {
            return builtIn
        }
        return rules
    }

    func save() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: Self.fileURL, options: .atomic)
    }

    static var configurationURL: URL { fileURL }
}
