import Foundation

/// Names, product names and jargon Whisper keeps getting wrong. The terms are fed to the
/// transcription as an initial prompt (which biases the decoder) and repeated to the style
/// pass so the spelling survives the rewrite.
enum Vocabulary {
    /// Whisper caps its initial prompt at 224 tokens; past that the API silently truncates,
    /// so keep the list short and let the oldest terms fall off rather than send garbage.
    static let maxPromptCharacters = 700

    static var terms: [String] {
        get {
            (try? JSONDecoder().decode([String].self, from: Data(contentsOf: fileURL))) ?? []
        }
        set {
            let cleaned = newValue
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted]
            try? encoder.encode(cleaned).write(to: fileURL, options: .atomic)
        }
    }

    /// Comma-separated, truncated on a term boundary. Nil when there is nothing to say.
    static var promptHint: String? {
        var joined = ""
        for term in terms {
            let candidate = joined.isEmpty ? term : joined + ", " + term
            if candidate.count > maxPromptCharacters { break }
            joined = candidate
        }
        return joined.isEmpty ? nil : joined
    }

    static let fileURL = AppSupport.file("vocabulary.json")

    // MARK: - Matching

    /// Letters and digits only, lowercased. Comparing this way is what lets "Hub Spot" and
    /// "HubSpot" be seen as the same name split in two, which is how speech recognition
    /// usually fails a product name nobody has told it about.
    static func despace(_ text: String) -> String {
        text.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// How far apart two spellings are, in single-character edits. Levenshtein, two rows.
    static func editDistance(_ a: String, _ b: String) -> Int {
        let left = Array(a), right = Array(b)
        guard !left.isEmpty else { return right.count }
        guard !right.isEmpty else { return left.count }

        var previous = Array(0...right.count)
        var current = [Int](repeating: 0, count: right.count + 1)
        for i in 1...left.count {
            current[0] = i
            for j in 1...right.count {
                let substitution = previous[j - 1] + (left[i - 1] == right[j - 1] ? 0 : 1)
                current[j] = min(previous[j] + 1, current[j - 1] + 1, substitution)
            }
            swap(&previous, &current)
        }
        return previous[right.count]
    }

    /// How far apart two spellings are, when they are close enough to be the same name, and
    /// nil when they are not.
    static func nearMissDistance(_ a: String, _ b: String) -> Int? {
        let left = despace(a), right = despace(b)
        guard !left.isEmpty, !right.isEmpty else { return nil }
        let distance = editDistance(left, right)
        return distance <= max(2, min(left.count, right.count) / 2) ? distance : nil
    }

    /// Rewrites every near miss of a known term to the term's own spelling.
    ///
    /// Used on the on-screen text before it is handed to the model as a spelling authority.
    /// Dictating repeatedly into one document fills it with the app's own earlier mistakes, and
    /// the model then treats those as correct. Measured against the live API: with an earlier
    /// misspelling of a product name sitting in the document, the model refused to write the
    /// right spelling however the instruction was worded, and with the document cleaned first
    /// it got it right every time. A wrong
    /// replacement here costs nothing, because this text is only ever a hint: it is never shown
    /// to the user and never inserted anywhere.
    static func applying(_ terms: [String], to text: String) -> String {
        guard !terms.isEmpty else { return text }
        let targets = terms.map { (term: $0, width: $0.split(separator: " ").count) }
        var words = text.split(separator: " ", omittingEmptySubsequences: false).map(String.init)

        /// The closest term to the words starting here, if any is close enough.
        func match(at index: Int) -> (term: String, width: Int, distance: Int)? {
            var best: (term: String, width: Int, distance: Int)?
            for target in targets {
                // A term can arrive split into more words than it has, or joined into fewer, so
                // look one word either side of its own length and no further. Casting a wider
                // net made a two-word window swallow the innocent word next to the name.
                for width in max(1, target.width - 1)...(target.width + 1) where index + width <= words.count {
                    let window = words[index..<(index + width)].joined(separator: " ")
                    guard let distance = nearMissDistance(window, target.term) else { continue }
                    let better = best.map { distance < $0.distance || (distance == $0.distance && width < $0.width) }
                    if better ?? true { best = (target.term, width, distance) }
                }
            }
            return best
        }

        var index = 0
        while index < words.count {
            guard let best = match(at: index) else {
                index += 1
                continue
            }
            // A window that starts one word later and fits better means this word is not part
            // of the name, it is the word in front of it. Without this, "di Acme Srl" matched
            // as a whole and the "di" disappeared.
            if let next = match(at: index + 1), next.distance < best.distance {
                index += 1
                continue
            }
            if words[index..<(index + best.width)].joined(separator: " ") == best.term {
                index += best.width // already spelled right, step over it
            } else {
                words.replaceSubrange(index..<(index + best.width), with: [best.term])
                index += 1
            }
        }
        return words.joined(separator: " ")
    }
}
