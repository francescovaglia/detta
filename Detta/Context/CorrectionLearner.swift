import AppKit
import ApplicationServices
import Foundation

/// Learns spellings from what the user fixes by hand.
///
/// After text is inserted the field is read again, and the two versions are diffed word by
/// word. A word swapped for a near miss of itself is speech recognition having mangled a name,
/// so the spelling the user typed is added to the vocabulary and biases every later
/// transcription. A word swapped for something unrelated is the user changing their mind, and
/// is ignored.
///
/// Every pass publishes a `Report`, because a silent learner cannot be told apart from a
/// broken one.
enum CorrectionLearner {
    private static let enabledKey = "learnFromCorrections"

    static var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    /// The fallback read, for a field nobody ever presses Return in: a mail body, a note, a
    /// code editor. In a chat the Return snapshot has usually already won by now.
    private static let settleDelay: TimeInterval = 20

    /// Budgets for the two reads. The deferred one can afford the normal walk; the one on the
    /// Return keystroke is blocking the user's keypress and has to stay invisible.
    private static let deferredTimeout: Float = 0.2
    private static let deferredBudget: TimeInterval = 0.4

    /// How long after Return to look again. Long enough for the app to have processed the
    /// keystroke and emptied its composer, short enough that the confirmation still reads as
    /// belonging to what just happened.
    private static let commitSettle: TimeInterval = 0.5
    private static let commitTimeout: Float = 0.05
    private static let commitBudget: TimeInterval = 0.06

    /// The diff is O(n*m), and a page-sized field is not a correction anyway.
    private static let maxTokens = 300

    /// Only the first 700 characters of the vocabulary reach Whisper, so a longer list is
    /// mostly decorative. This is generous enough to keep the hand-written entries too.
    private static let maxTerms = 200

    // MARK: - Reporting

    struct Outcome: Identifiable, Sendable {
        let id = UUID()
        var heard: String
        var corrected: String
        /// "learned", or the reason it was not.
        var verdict: String
        var learned: Bool
    }

    struct Report: Sendable {
        var at: Date
        var inserted: String
        var observed: String?
        /// Which read produced `observed`, in words, for the Activity tab.
        var trigger: String
        var outcomes: [Outcome]
        var learned: [String]
    }

    @MainActor static var onReport: ((Report) -> Void)?

    // MARK: - Watching

    /// AXUIElement is a CF type and safe to call from any thread, but it is not Sendable.
    private struct ElementBox: @unchecked Sendable {
        let element: AXUIElement
    }

    private struct Pending {
        let box: ElementBox
        let inserted: String
        /// What the field held the last time Return was pressed. In a chat this is the only
        /// copy that survives, because sending empties the composer.
        var committed: String?
    }

    @MainActor private static var pending: Pending?
    @MainActor private static var timer: Task<Void, Never>?

    @MainActor
    static func watch(inserted: String) {
        guard isEnabled, inserted.count >= 4, let focused = focusedElement() else { return }

        // Dictating again before the last one settled used to drop whatever had been fixed in
        // between. Close out the old watch first, reading the field while it is still there.
        if let previous = pending {
            timer?.cancel()
            finish(live: text(of: previous.box.element, timeout: commitTimeout, budget: commitBudget))
        }

        let box = ElementBox(element: focused)
        pending = Pending(box: box, inserted: inserted, committed: nil)
        timer = schedule(box, after: settleDelay, closeIfEmptied: false)
    }

    /// The deferred read.
    ///
    /// `closeIfEmptied` is what tells a Return that sent the message from a Return that added a
    /// line: only the first one leaves the field empty. Without it, closing early after every
    /// Return would freeze the judgement on a half-written mail and lose whatever was corrected
    /// afterwards.
    @MainActor
    private static func schedule(_ box: ElementBox, after delay: TimeInterval, closeIfEmptied: Bool) -> Task<Void, Never> {
        Task.detached(priority: .background) {
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            let live = text(of: box.element, timeout: deferredTimeout, budget: deferredBudget)
            await MainActor.run {
                if closeIfEmptied, let live, !live.isEmpty {
                    // Still holding text, so that Return was a newline. Back to the long wait.
                    timer = schedule(box, after: settleDelay, closeIfEmptied: false)
                    return
                }
                finish(live: live)
            }
        }
    }

    /// Called from the event tap the instant Return goes down, before the app sees it.
    ///
    /// This only takes a copy. Judging it here would mean running the spell checker inside a
    /// keystroke, and the whole point of this path is that the user never feels it.
    @MainActor
    static func commit() {
        guard var current = pending else { return }
        // The snapshot is best effort. It fails in apps whose field cannot be read inside the
        // keystroke budget, and bailing out here used to cancel the short follow-up read too,
        // so those apps silently kept the twenty second wait and looked broken.
        if let now = text(of: current.box.element, timeout: commitTimeout, budget: commitBudget) {
            current.committed = now
            pending = current
        }

        // Return usually means the sentence is finished, so stop waiting out the full settle
        // delay: a confirmation that lands 20 seconds later reads as nothing having happened.
        // The short read that follows is what decides whether this Return really ended it.
        timer?.cancel()
        timer = schedule(current.box, after: commitSettle, closeIfEmptied: true)
    }

    /// Prefers what is on screen now and falls back to the Return snapshot.
    ///
    /// The order matters both ways. In a chat the field is empty by now, so the snapshot is
    /// all there is. In a mail body, where Return is a newline rather than a send, the live
    /// text is the finished version and the snapshot was the half-typed one.
    @MainActor
    private static func finish(live: String?) {
        guard let current = pending else { return }
        pending = nil
        timer = nil

        let observed = live ?? current.committed
        let trigger: String
        if live != nil {
            trigger = "read back from the field"
        } else if current.committed != nil {
            trigger = "captured when you pressed Return"
        } else {
            trigger = "the field could not be read"
        }

        var report = Report(
            at: Date(), inserted: current.inserted, observed: observed,
            trigger: trigger, outcomes: [], learned: []
        )
        if let observed, observed != current.inserted {
            report.outcomes = judgeAll(inserted: current.inserted, current: observed)
            report.learned = store(report.outcomes.filter(\.learned).map(\.corrected))

            // A term that passed every test but was already on the list is not a new lesson,
            // and reporting it as one would make the Activity tab claim work it did not do.
            let added = Set(report.learned.map { $0.lowercased() })
            let known = Set(Vocabulary.terms.map { $0.lowercased() })
            report.outcomes = report.outcomes.map { outcome in
                guard outcome.learned, !added.contains(outcome.corrected.lowercased()) else { return outcome }
                var seen = outcome
                seen.verdict = known.contains(outcome.corrected.lowercased())
                    ? "already in the vocabulary" : "seen once, learned if you fix it again"
                seen.learned = false
                return seen
            }
        }
        onReport?(report)
    }

    // MARK: - Judging

    enum Verdict {
        case learn
        case reject(String)
    }

    @MainActor
    static func judgeAll(inserted: String, current: String) -> [Outcome] {
        replacements(from: tokenize(inserted), to: tokenize(current)).map { pair in
            switch judge(pair.old, pair.new) {
            case .learn:
                return Outcome(heard: pair.old, corrected: normalize(pair.new), verdict: "learned", learned: true)
            case .reject(let why):
                return Outcome(heard: pair.old, corrected: normalize(pair.new), verdict: why, learned: false)
            }
        }
    }

    /// Is this swap a mangled name being put right, or the user changing their mind?
    ///
    /// Two tests. The swap has to be a near miss once spacing is ignored, which is what rules
    /// out a rewrite. Then it has to look like a term rather than an ordinary word.
    ///
    /// That second test used to be "the system spell checker does not know it", and that was
    /// wrong: the checker calls a camel-case product name a perfectly good word, because it
    /// reads it as two words it knows. The one case this feature exists for was being thrown away
    /// by the filter meant to protect it. The shape of the word, and whether the recogniser
    /// split it in two, say far more than the dictionary does.
    @MainActor
    static func judge(_ heard: String, _ corrected: String) -> Verdict {
        let old = normalize(heard)
        let new = normalize(corrected)

        guard new.count >= 4 else { return .reject("too short to be worth teaching") }
        guard new.count <= 60 else { return .reject("too long to be a term") }
        guard new.allSatisfy({ $0.isLetter || $0 == "'" || $0 == "-" || $0 == " " }) else {
            return .reject("not a word")
        }
        // Case-sensitive: fixing "empire flippers" to "Empire Flippers" is a correction worth
        // learning, because teaching the capitalisation is most of what a brand name needs.
        guard !old.isEmpty, old != new else { return .reject("nothing changed") }

        let a = despace(old)
        let b = despace(new)
        let distance = editDistance(a, b)
        let tolerance = max(2, min(a.count, b.count) / 2)
        guard distance <= tolerance else {
            return .reject("too different to be the same word (\(distance) edits, \(tolerance) allowed)")
        }

        // A word read while it was still being typed ("chiud" on the way to "chiudi") is not
        // a correction, it is half of one.
        let oldWords = words(old).map { $0.lowercased() }
        let newWords = words(new).map { $0.lowercased() }
        if newWords.count == oldWords.count,
           zip(oldWords, newWords).contains(where: { $0 != $1 && ($0.hasPrefix($1) || $1.hasPrefix($0)) }) {
            return .reject("a word cut off mid-typing")
        }

        guard looksLikeATerm(new) else {
            return .reject("an ordinary word, so a change of wording")
        }
        return .learn
    }

    /// A name, a product or jargon rather than a plain word.
    ///
    /// An inner capital gives away a product name (HubSpot, PostHog), a leading capital a
    /// person or a place, and being unknown to the dictionary marks jargon (kubectl, Dokploy).
    /// Any one of them is enough: the near-miss test above has already thrown out the words
    /// that have nothing to do with each other.
    ///
    /// Every word has to qualify, and a capital only counts on a word the dictionary does not
    /// know in lower case. The looser test (any one word, any capital) learned "OK facciamolo",
    /// "io Forse" and "su un" from capitals at the start of a sentence and from words split in
    /// two, and the style pass then forced them onto speech: "fai ota" came out "fai OK
    /// facciamolo". A multi-word term whose words are all capitalised ("Acme Srl", "Fitbit
    /// Air") still passes.
    @MainActor
    static func looksLikeATerm(_ text: String) -> Bool {
        let parts = words(text)
        guard !parts.isEmpty else { return false }
        let allCapitalised = parts.count > 1 && parts.allSatisfy { $0.first?.isUppercase == true }
        return parts.allSatisfy { word in
            if word.dropFirst().contains(where: \.isUppercase) { return true }
            if word.count >= 3, !isDictionaryWord(word.lowercased()) { return true }
            return allCapitalised && parts.contains { isTermWord($0) }
        }
    }

    /// One word that would pass on its own: an inner capital or unknown to the dictionary.
    @MainActor
    private static func isTermWord(_ word: String) -> Bool {
        word.dropFirst().contains(where: \.isUppercase)
            || (word.count >= 3 && !isDictionaryWord(word.lowercased()))
    }

    /// Known in Italian or in English, the two languages this is dictated in.
    @MainActor
    static func isDictionaryWord(_ word: String) -> Bool {
        ["it", "en"].contains { language in
            NSSpellChecker.shared.checkSpelling(
                of: word, startingAt: 0, language: language, wrap: false,
                inSpellDocumentWithTag: 0, wordCount: nil
            ).location == NSNotFound
        }
    }

    // MARK: - Storing

    @MainActor
    private static func store(_ candidates: [String]) -> [String] {
        guard !candidates.isEmpty else { return [] }
        var terms = Vocabulary.terms
        let known = Set(terms.map { $0.lowercased() })
        let unknown = candidates.filter { !known.contains($0.lowercased()) }
        // A term goes in on its second identical fix. A single fix is as likely to be a typo
        // in the correction itself ("Vendi" fixed to "Vedii", "Caldini" to "galdini"), and the
        // spell checker cannot tell those from jargon: both are words it does not know.
        let fresh = confirmedOnRepeat(unknown)
        guard !fresh.isEmpty else { return [] }

        // Newest first: `Vocabulary.promptHint` fills its budget from the top and drops the
        // tail, so a term appended to the end of a long list would never reach Whisper.
        terms = fresh + terms
        Vocabulary.terms = Array(terms.prefix(maxTerms))
        return fresh
    }

    private static let pendingKey = "pendingTerms"

    /// Returns the candidates already seen once and remembers the rest for next time.
    @MainActor
    static func confirmedOnRepeat(_ candidates: [String], defaults: UserDefaults = .standard) -> [String] {
        var pending = defaults.stringArray(forKey: pendingKey) ?? []
        var confirmed: [String] = []
        for term in candidates {
            if let index = pending.firstIndex(of: term) {
                pending.remove(at: index)
                confirmed.append(term)
            } else {
                pending.insert(term, at: 0)
            }
        }
        // ponytail: capped list, oldest dropped; a name fixed once months ago starts over.
        defaults.set(Array(pending.prefix(maxTerms)), forKey: pendingKey)
        return confirmed
    }

    // MARK: - Word diff

    struct Replacement: Equatable {
        var old: String
        var new: String
    }

    static func tokenize(_ text: String) -> [String] {
        text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    }

    static func words(_ text: String) -> [String] {
        text.split(separator: " ").map(String.init)
    }

    /// Trims the punctuation off each word and collapses the spacing.
    static func normalize(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace })
            .map { $0.trimmingCharacters(in: CharacterSet.alphanumerics.inverted) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    static func despace(_ text: String) -> String { Vocabulary.despace(text) }

    static func editDistance(_ a: String, _ b: String) -> Int { Vocabulary.editDistance(a, b) }

    /// The runs of words that differ between the two versions, in order.
    ///
    /// A longest-common-subsequence alignment, then each stretch where words were removed and
    /// others put in their place. Short runs only: anything longer is a rewritten sentence
    /// rather than a corrected name, and guessing at it would poison the vocabulary.
    static func replacements(from old: [String], to new: [String]) -> [Replacement] {
        guard !old.isEmpty, !new.isEmpty, old.count <= maxTokens, new.count <= maxTokens else { return [] }

        var lengths = [[Int]](repeating: [Int](repeating: 0, count: new.count + 1), count: old.count + 1)
        for i in stride(from: old.count - 1, through: 0, by: -1) {
            for j in stride(from: new.count - 1, through: 0, by: -1) {
                lengths[i][j] = old[i] == new[j]
                    ? lengths[i + 1][j + 1] + 1
                    : max(lengths[i + 1][j], lengths[i][j + 1])
            }
        }

        var result: [Replacement] = []
        var i = 0, j = 0
        // Both loops run until *both* sides are exhausted, not until either is. Stopping at
        // the shorter one dropped any correction on the last word of the sentence, which is
        // where a mangled name lands about as often as anywhere else.
        while i < old.count || j < new.count {
            if i < old.count, j < new.count, old[i] == new[j] {
                i += 1
                j += 1
                continue
            }
            var removed: [String] = []
            var added: [String] = []
            while i < old.count || j < new.count {
                if i < old.count, j < new.count, old[i] == new[j] { break }
                if j >= new.count || (i < old.count && lengths[i + 1][j] >= lengths[i][j + 1]) {
                    removed.append(old[i])
                    i += 1
                } else {
                    added.append(new[j])
                    j += 1
                }
            }
            if !removed.isEmpty, !added.isEmpty, removed.count + added.count <= 4 {
                result.append(Replacement(
                    old: removed.joined(separator: " "),
                    new: added.joined(separator: " ")
                ))
            }
        }
        return result
    }

    // MARK: - Accessibility

    private static func focusedElement() -> AXUIElement? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(axApp, FocusContext.Capture.messagingTimeout)

        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        return (focused as! AXUIElement)
    }

    /// The field's own value, or the text of its descendants when it has none. A
    /// contenteditable composer, which is where most of these corrections happen, only has
    /// the second.
    private static func text(of element: AXUIElement, timeout: Float, budget: TimeInterval) -> String? {
        AXUIElementSetMessagingTimeout(element, timeout)

        var value: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value) == .success,
           let string = value as? String, !string.isEmpty {
            return string
        }
        // Before the subtree walk, because this asks the element itself while the walk has to
        // guess from its descendants.
        if let exact = rangeText(of: element) { return exact }
        return FocusContext.collectText(from: element, budget: budget)
    }

    /// For a web page pretending to be a text field.
    ///
    /// A `contenteditable` in Chromium arrives as a group or a combo box whose `kAXValue` is the
    /// empty string, which is what WhatsApp Web, Slack and most chat apps in a browser are made
    /// of. Asking the element for characters 0..<n is scoped to that element. The text-marker
    /// API is not, and was measured handing back 2762 characters of the whole page for a single
    /// search box, so it is no use here.
    private static func rangeText(of element: AXUIElement) -> String? {
        var count: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, "AXNumberOfCharacters" as CFString, &count) == .success,
              let length = count as? Int, length > 0, length <= maxCharacters
        else { return nil }

        var range = CFRange(location: 0, length: length)
        guard let wrapped = AXValueCreate(.cfRange, &range) else { return nil }

        var value: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element, kAXStringForRangeParameterizedAttribute as CFString, wrapped, &value
        ) == .success, let text = value as? String else { return nil }

        // Object-replacement characters stand in for inline images and emoji, and would count as
        // differences against the text that was inserted.
        let cleaned = text.replacingOccurrences(of: "\u{FFFC}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    /// A field longer than this is a document, not a dictated sentence to compare against.
    private static let maxCharacters = 4000
}
