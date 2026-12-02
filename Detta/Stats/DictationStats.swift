import Foundation

/// Running totals for the Stats pane, one record per calendar day.
///
/// Kept apart from `RunLog` on purpose: the run log is halved when it grows, and a lifetime
/// word count that shrinks every few months would be worse than none. A day here is a few
/// numbers, so this file stays small for years.
@MainActor
enum DictationStats {
    struct Day: Codable {
        var dictations = 0
        var words = 0
        /// Words from runs whose recording length is known, the only ones a pace can use.
        var timedWords = 0
        var audioSeconds: Double = 0
        /// From letting go of the key to the text landing, summed.
        var waitSeconds: Double = 0
        var wordsByApp: [String: Int] = [:]
        var longestSeconds: Double = 0
        var longestWords = 0
    }

    private static let url = AppSupport.file("stats.json")
    private static var cache: [String: Day]?

    static var days: [String: Day] {
        if let cache { return cache }
        let loaded = load() ?? backfill()
        cache = loaded
        return loaded
    }

    static func record(at date: Date, app: String, transcript: String, audioSeconds: Double?, waitSeconds: Double) {
        var all = days
        let key = dayKey(date)
        var day = all[key] ?? Day()
        add(to: &day, app: app, words: wordCount(transcript), audioSeconds: audioSeconds, waitSeconds: waitSeconds)
        all[key] = day
        cache = all
        save(all)
    }

    static func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: { $0.isWhitespace }).count
    }

    /// Local calendar day: "today" in the pane is the user's today, not UTC's.
    static func dayKey(_ date: Date) -> String {
        let parts = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    private static func add(to day: inout Day, app: String, words: Int, audioSeconds: Double?, waitSeconds: Double) {
        day.dictations += 1
        day.words += words
        day.waitSeconds += waitSeconds
        day.wordsByApp[app, default: 0] += words
        if let audioSeconds, audioSeconds > 0 {
            day.timedWords += words
            day.audioSeconds += audioSeconds
            if audioSeconds > day.longestSeconds {
                day.longestSeconds = audioSeconds
                day.longestWords = words
            }
        }
    }

    private static func load() -> [String: Day]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode([String: Day].self, from: data)
    }

    private static func save(_ all: [String: Day]) {
        guard let data = try? JSONEncoder().encode(all) else { return }
        try? data.write(to: url, options: .atomic)
    }

    /// First run only: rebuilds the totals from whatever the run log still holds, so the pane
    /// does not open on zero for someone who has been dictating for weeks.
    private static func backfill() -> [String: Day] {
        var all: [String: Day] = [:]
        guard let text = try? String(contentsOf: RunLog.url, encoding: .utf8) else { return all }
        let parser = ISO8601DateFormatter()
        for line in text.split(separator: "\n") {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let transcript = object["transcript"] as? String,
                  let stamp = object["at"] as? String, let date = parser.date(from: stamp) else { continue }
            var day = all[dayKey(date)] ?? Day()
            add(to: &day, app: object["app"] as? String ?? "unknown", words: wordCount(transcript),
                audioSeconds: object["audioSeconds"] as? Double, waitSeconds: object["seconds"] as? Double ?? 0)
            all[dayKey(date)] = day
        }
        save(all)
        return all
    }
}
