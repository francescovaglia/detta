import Charts
import SwiftUI

/// The numbers worked out from the daily totals, apart from the view so the view only lays out.
@MainActor
struct StatsSummary {
    /// The typing speed time saved is measured against: a fair touch typist, stated in the
    /// pane so the number is never read as more precise than it is.
    static let typingPace: Double = 40

    let totalWords: Int
    let dictations: Int
    let firstDay: Date?
    let todayWords: Int
    let streak: Int
    /// Words per minute of recording, silences included. Nil until there is a minute of audio.
    let pace: Double?
    let savedSeconds: Double?
    let averageWait: Double?
    let lastDays: [(day: Date, words: Int)]
    let topApps: [(bundleID: String, words: Int)]
    let longest: (seconds: Double, words: Int)?

    init(days: [String: DictationStats.Day], now: Date = Date()) {
        let calendar = Calendar.current
        let all = days.values
        totalWords = all.reduce(0) { $0 + $1.words }
        dictations = all.reduce(0) { $0 + $1.dictations }
        firstDay = days.keys.min().flatMap(Self.date)
        todayWords = days[DictationStats.dayKey(now)]?.words ?? 0

        var run = 0
        var cursor = calendar.startOfDay(for: now)
        if (days[DictationStats.dayKey(cursor)]?.dictations ?? 0) == 0 {
            cursor = calendar.date(byAdding: .day, value: -1, to: cursor) ?? cursor
        }
        while (days[DictationStats.dayKey(cursor)]?.dictations ?? 0) > 0 {
            run += 1
            cursor = calendar.date(byAdding: .day, value: -1, to: cursor) ?? cursor
        }
        streak = run

        let timedWords = all.reduce(0) { $0 + $1.timedWords }
        let audio = all.reduce(0) { $0 + $1.audioSeconds }
        let wait = all.reduce(0) { $0 + $1.waitSeconds }
        let pace = audio >= 60 ? Double(timedWords) / audio * 60 : nil
        self.pace = pace
        averageWait = dictations > 0 ? wait / Double(dictations) : nil
        if let pace, pace > 0 {
            // Typing it, against saying it (at the measured pace) and waiting for the text.
            let typing = Double(totalWords) / Self.typingPace * 60
            let speaking = Double(totalWords) / pace * 60
            savedSeconds = max(0, typing - speaking - wait)
        } else {
            savedSeconds = nil
        }

        // From the first recorded day, so a new install does not open on a month of empty
        // bars, but never fewer than two weeks or more than thirty days.
        let today = calendar.startOfDay(for: now)
        let sinceFirst = firstDay.map { calendar.dateComponents([.day], from: $0, to: today).day ?? 0 } ?? 0
        let span = min(30, max(14, sinceFirst + 1))
        lastDays = (0..<span).reversed().compactMap { offset in
            guard let day = calendar.date(byAdding: .day, value: -offset, to: calendar.startOfDay(for: now)) else { return nil }
            return (day, days[DictationStats.dayKey(day)]?.words ?? 0)
        }

        var byApp: [String: Int] = [:]
        for day in all { byApp.merge(day.wordsByApp, uniquingKeysWith: +) }
        topApps = byApp.filter { $0.key != "unknown" && $0.value > 0 }
            .sorted { $0.value > $1.value }
            .prefix(5)
            .map { ($0.key, $0.value) }

        longest = all.max { $0.longestSeconds < $1.longestSeconds }
            .flatMap { $0.longestSeconds > 0 ? ($0.longestSeconds, $0.longestWords) : nil }
    }

    private static func date(_ key: String) -> Date? {
        let parts = key.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return Calendar.current.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }
}

/// How much has been dictated, how fast, and where.
///
/// One number leads: the lifetime word count, as large as the pane allows, because it is the
/// answer to "how much do I use this". Three tiles answer the next questions (how fast, what
/// it saved, am I keeping it up), then the last month, then where the words went. Everything
/// below the tiles is smaller and quieter, in that order.
struct StatsSettings: View {
    private let summary = StatsSummary(days: DictationStats.days)
    /// The pane's words are English, so its numbers and dates are too: "since 8 ottobre" in an
    /// English sentence reads as a bug.
    static let locale = Locale(identifier: "en_GB")

    var body: some View {
        if summary.dictations == 0 {
            ContentUnavailableView(
                "Nothing dictated yet",
                systemImage: "chart.bar",
                description: Text("Hold ⌃Space and talk. Your numbers start here.")
            )
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    hero
                    tiles
                    month
                    if !summary.topApps.isEmpty { apps }
                    facts
                }
                .padding(28)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    // MARK: Hero

    private var hero: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(summary.totalWords.formatted(.number.locale(Self.locale)))
                .font(.system(size: 56, weight: .bold, design: .rounded))
                .tracking(-1.5)
                .monospacedDigit()
            Text("words dictated")
                .font(.title3.weight(.medium))
            Text(heroCaption)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private var heroCaption: String {
        let count = "\(summary.dictations.formatted(.number.locale(Self.locale))) dictation\(summary.dictations == 1 ? "" : "s")"
        guard let first = summary.firstDay else { return count }
        return "\(count) since \(first.formatted(.dateTime.day().month(.wide).locale(Self.locale)))"
    }

    // MARK: Tiles

    private var tiles: some View {
        HStack(spacing: 12) {
            StatTile(
                title: "Pace",
                value: summary.pace.map { "\(Int($0.rounded()))" } ?? "–",
                unit: "wpm",
                caption: summary.pace.map { "\(String(format: "%.1f", $0 / StatsSummary.typingPace))× typing speed" }
                    ?? "after a minute of speech"
            )
            StatTile(
                title: "Time saved",
                value: summary.savedSeconds.map(Self.duration) ?? "–",
                unit: nil,
                caption: "against typing at \(Int(StatsSummary.typingPace)) wpm"
            )
            StatTile(
                title: "Streak",
                value: "\(summary.streak)",
                unit: summary.streak == 1 ? "day" : "days",
                caption: summary.todayWords > 0 ? "\(summary.todayWords.formatted(.number.locale(Self.locale))) words today" : "nothing yet today"
            )
        }
    }

    // MARK: Month

    private var month: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionTitle("Last \(summary.lastDays.count) days")
            Chart(summary.lastDays, id: \.day) { entry in
                BarMark(
                    x: .value("Day", entry.day, unit: .day),
                    y: .value("Words", entry.words)
                )
                .foregroundStyle(Calendar.current.isDateInToday(entry.day) ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(Color(nsColor: .tertiaryLabelColor)))
                .cornerRadius(3)
            }
            .chartXAxis {
                AxisMarks(values: .stride(by: .day, count: 7)) { _ in
                    AxisValueLabel(format: .dateTime.day().month(.abbreviated).locale(Self.locale))
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { _ in
                    AxisGridLine()
                    AxisValueLabel()
                }
            }
            .frame(height: 150)
            .environment(\.locale, Self.locale)
        }
    }

    // MARK: Apps

    private var apps: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionTitle("Where the words went")
            let top = summary.topApps.first?.words ?? 1
            VStack(spacing: 10) {
                ForEach(summary.topApps, id: \.bundleID) { app in
                    HStack(spacing: 10) {
                        if let icon = AppDirectory.icon(for: app.bundleID) {
                            Image(nsImage: icon).resizable().frame(width: 22, height: 22)
                        } else {
                            Image(systemName: "app.dashed").frame(width: 22, height: 22).foregroundStyle(.secondary)
                        }
                        Text(AppDirectory.name(for: app.bundleID))
                            .frame(width: 130, alignment: .leading)
                            .lineLimit(1)
                        GeometryReader { proxy in
                            Capsule()
                                .fill(.tertiary)
                                .frame(width: max(4, proxy.size.width * CGFloat(app.words) / CGFloat(top)))
                        }
                        .frame(height: 6)
                        Text(app.words.formatted(.number.locale(Self.locale)))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 70, alignment: .trailing)
                    }
                }
            }
        }
    }

    // MARK: Facts

    private var facts: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let longest = summary.longest {
                Fact(symbol: "timer", text: "Longest dictation: \(Self.duration(longest.seconds)), \(longest.words.formatted(.number.locale(Self.locale))) words")
            }
            if let wait = summary.averageWait {
                Fact(symbol: "bolt", text: "Text lands \(String(format: "%.1f", wait)) s after you let go, on average")
            }
            Fact(symbol: "book", text: "About \(max(1, summary.totalWords / 250).formatted(.number.locale(Self.locale))) pages of a book, at 250 words a page")
        }
        .font(.callout)
        .foregroundStyle(.secondary)
    }

    static func duration(_ seconds: Double) -> String {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = seconds >= 3600 ? [.hour, .minute] : seconds >= 60 ? [.minute, .second] : [.second]
        formatter.unitsStyle = .abbreviated
        var calendar = Calendar.current
        calendar.locale = locale
        formatter.calendar = calendar
        return formatter.string(from: seconds) ?? "\(Int(seconds)) s"
    }
}

private struct StatTile: View {
    let title: String
    let value: String
    let unit: String?
    let caption: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(value)
                    .font(.system(size: 28, weight: .semibold, design: .rounded))
                    .tracking(-0.5)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                if let unit {
                    Text(unit).font(.callout).foregroundStyle(.secondary)
                }
            }
            Text(caption)
                .font(.caption)
                .foregroundStyle(.tertiary)
                .lineLimit(2)
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 104, alignment: .topLeading)
        .background(.background.secondary, in: .rect(cornerRadius: 12))
    }
}

private struct SectionTitle: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text).font(.headline)
    }
}

private struct Fact: View {
    let symbol: String
    let text: String

    var body: some View {
        Label {
            Text(text)
        } icon: {
            Image(systemName: symbol).frame(width: 18)
        }
    }
}
