import Foundation

/// Where the editable configuration lives.
///
/// One place rather than a path built in each file, so two copies of the string never drift.
enum AppSupport {
    static let directory: URL = {
        let manager = FileManager.default
        let base = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let current = base.appendingPathComponent("Detta", isDirectory: true)
        try? manager.createDirectory(at: current, withIntermediateDirectories: true)
        return current
    }()

    static func file(_ name: String) -> URL { directory.appendingPathComponent(name) }
}
