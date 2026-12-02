import Foundation

/// One JSON line per dictation, kept on disk so a misheard run can be looked at after the
/// fact. The Activity tab holds only the last one, and the bad run is rarely the last.
///
/// Holds what was said, so it stays in Application Support and never leaves the Mac.
enum RunLog {
    static let url = AppSupport.file("runs.jsonl")
    /// ponytail: halves the file past this size instead of rotating; enough for a few
    /// thousand runs.
    private static let limit = 1_000_000
    private static let queue = DispatchQueue(label: "io.tild.detta.runlog", qos: .utility)

    static func append(_ entry: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys]) else { return }
        queue.async {
            var line = data
            line.append(0x0A)
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: line)
            } else {
                try? line.write(to: url)
            }
            trim()
        }
    }

    private static func trim() {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int,
              size > limit, let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        let lines = text.split(separator: "\n")
        try? (lines.suffix(lines.count / 2).joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
    }
}

/// Opt-in copy of each recording, so another transcriber can be measured on real dictations
/// against what Groq heard. Off unless `defaults write io.tild.detta keepAudio -bool true`.
/// Audio is more personal than the text, so it never leaves this folder and is capped.
enum AudioArchive {
    static let folder = AppSupport.file("audio")
    private static let keep = 300

    /// The file name logged next to the run, or nil when archiving is off.
    static func save(_ wav: Data, at date: Date) -> String? {
        guard UserDefaults.standard.bool(forKey: "keepAudio") else { return nil }
        let name = ISO8601DateFormatter().string(from: date).replacingOccurrences(of: ":", with: "-") + ".wav"
        DispatchQueue.global(qos: .utility).async {
            let manager = FileManager.default
            try? manager.createDirectory(at: folder, withIntermediateDirectories: true)
            try? wav.write(to: folder.appendingPathComponent(name))
            // ISO names sort by time, so the oldest are first.
            let files = ((try? manager.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".wav") }.sorted()
            for old in files.dropLast(keep) { try? manager.removeItem(at: folder.appendingPathComponent(old)) }
        }
        return name
    }
}
