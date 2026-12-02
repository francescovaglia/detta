import Foundation

/// Puts Italian numbers and part codes back into digits after Parakeet, which writes them out
/// as words: "D ventotto" for D28, "duemila venticinque" for 2025, "più uno" for P1.
///
/// The rewrite cannot be relied on for this: dictation into an app without a rule of its own
/// is not rewritten at all, and that is most dictation. FluidAudio ships an inverse text
/// normaliser, but it has no Italian: "duemila venticinque" comes back untouched.
///
/// Numbers up to ten stay words, as Whisper leaves them ("queste due cose"), unless they are
/// part of a code. "mille" on its own stays too ("mille grazie").
enum SpokenNumbers {
    static func normalize(_ text: String) -> String {
        var tokens = text.split(separator: " ", omittingEmptySubsequences: false).map(Token.init)
        var i = 0
        while i < tokens.count {
            // Digits are only touched to join a code ("A 25"), never re-spelled.
            let isDigits = !tokens[i].core.isEmpty && tokens[i].core.allSatisfy(\.isASCII) && Int(tokens[i].core) != nil
            guard let first = value(tokens[i].core) ?? (isDigits ? Int(tokens[i].core) : nil) else { i += 1; continue }
            // "duemila venticinque": a round number followed by a smaller one is one number.
            var total = first, end = i
            while !isDigits, end + 1 < tokens.count, tokens[end].trail.isEmpty,
                  let next = value(tokens[end + 1].core), joins(total, next) {
                total += next
                end += 1
            }
            let previous = i > 0 && tokens[i - 1].trail.isEmpty ? tokens[i - 1].core : nil
            let digits: String?
            var start = i
            if let letter = previous, isCodeLetter(letter), !startsSentence(tokens, at: i - 1) {
                digits = letter + (isDigits ? tokens[i].core : String(total))
                start = i - 1
            } else if isDigits {
                digits = nil
            } else if previous?.lowercased() == "più", i == end, (1...99).contains(total),
                      tokens[i].core.lowercased() != "sei" {
                // ponytail: "più" + number read as a P code ("più uno" is how P1 comes out);
                // "più sei" is left alone because "più sei bravo" is ordinary Italian.
                digits = "P\(total)"
                start = i - 1
            } else if total > 10, !(i == end && tokens[i].core.lowercased() == "mille") {
                digits = String(total)
            } else {
                digits = nil
            }
            guard let digits else { i = end + 1; continue }
            let merged = Token(lead: tokens[start].lead, core: digits, trail: tokens[end].trail)
            tokens.replaceSubrange(start...end, with: [merged])
            i = start + 1
        }
        let joined = tokens.map(\.text).joined(separator: " ")
        // "cento per cento" has become "100 per 100" by now.
        return joined.replacingOccurrences(of: #"(\d+) per (cento|100)\b"#, with: "$1%", options: .regularExpression)
    }

    /// A single capital letter in mid-sentence, the way Parakeet writes the letter of a code.
    private static func isCodeLetter(_ word: String) -> Bool {
        word.count == 1 && word.first!.isUppercase && word.first!.isLetter
    }

    /// At the start of a sentence a lone capital is a word ("E", "A"), not a code.
    private static func startsSentence(_ tokens: [Token], at index: Int) -> Bool {
        index == 0 || tokens[index - 1].trail.contains { ".?!".contains($0) }
    }

    private static func joins(_ total: Int, _ next: Int) -> Bool {
        (total % 1000 == 0 && next < 1000) || (total % 100 == 0 && total < 1000 && next < 100)
    }

    private struct Token {
        var lead = "", core = "", trail = ""
        var text: String { lead + core + trail }

        init(lead: String, core: String, trail: String) {
            self.lead = lead
            self.core = core
            self.trail = trail
        }

        init(_ raw: Substring) {
            let start = raw.firstIndex { $0.isLetter || $0.isNumber } ?? raw.endIndex
            let end = raw.lastIndex { $0.isLetter || $0.isNumber }.map(raw.index(after:)) ?? start
            lead = String(raw[..<start])
            core = String(raw[start..<end])
            trail = String(raw[end...])
        }
    }

    private static let small: [String: Int] = [
        "zero": 0, "uno": 1, "due": 2, "tre": 3, "quattro": 4, "cinque": 5, "sei": 6, "sette": 7,
        "otto": 8, "nove": 9, "dieci": 10, "undici": 11, "dodici": 12, "tredici": 13,
        "quattordici": 14, "quindici": 15, "sedici": 16, "diciassette": 17, "diciotto": 18,
        "diciannove": 19,
    ]
    private static let tens: [String: Int] = [
        "venti": 20, "trenta": 30, "quaranta": 40, "cinquanta": 50, "sessanta": 60,
        "settanta": 70, "ottanta": 80, "novanta": 90,
    ]

    /// The value of one Italian number word, compounds included ("duemilaventicinque",
    /// "centottanta", "ventitré"). Nil for anything else.
    static func value(_ word: String) -> Int? {
        let w = word.lowercased().replacingOccurrences(of: "tré", with: "tre")
        guard !w.isEmpty else { return nil }
        if let v = small[w] ?? tens[w] { return v }
        if let r = w.range(of: "mila") {
            guard let head = value(String(w[..<r.lowerBound])), (2...999).contains(head) else { return nil }
            return plus(head * 1000, String(w[r.upperBound...]), below: 1000)
        }
        if w.hasPrefix("mille") { return plus(1000, String(w.dropFirst(5)), below: 1000) }
        if let r = w.range(of: "cent") {
            let headWord = String(w[..<r.lowerBound])
            guard let head = headWord.isEmpty ? 1 : value(headWord), (1...9).contains(head) else { return nil }
            // "cento", "centouno", and the elided "centotto", "centottanta".
            let rest = String(w[r.upperBound...])
            if rest == "o" { return head * 100 }
            return plus(head * 100, rest, below: 100) ?? plus(head * 100, String(rest.dropFirst()), below: 100)
        }
        for (name, ten) in tens {
            // "ventotto", "ventuno": the final vowel goes before "otto" and "uno".
            for stem in [name, String(name.dropLast())] where w.hasPrefix(stem) {
                if let unit = small[String(w.dropFirst(stem.count))], (1...9).contains(unit) { return ten + unit }
            }
        }
        return nil
    }

    private static func plus(_ base: Int, _ rest: String, below limit: Int) -> Int? {
        guard !rest.isEmpty else { return base }
        guard let more = value(rest), more < limit else { return nil }
        return base + more
    }
}
