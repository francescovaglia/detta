import AppKit
import UniformTypeIdentifiers

/// Bundle identifier to the app's real name and icon, so the prompt list reads like the Dock
/// instead of like a plist.
///
/// Results are cached because SwiftUI rebuilds the list on every keystroke in the prompt
/// editor next to it, and each miss is a LaunchServices lookup plus an icon read off disk.
@MainActor
enum AppDirectory {
    private static var cache: [String: Entry?] = [:]

    struct Entry {
        var name: String
        var icon: NSImage
    }

    static func entry(for bundleID: String) -> Entry? {
        if let cached = cache[bundleID] { return cached }
        let found = lookup(bundleID)
        cache[bundleID] = found
        return found
    }

    /// Falls back to the identifier itself: a rule for an app that is not installed on this
    /// Mac is still a valid rule, it just cannot show a name or an icon.
    static func name(for bundleID: String) -> String {
        entry(for: bundleID)?.name ?? bundleID
    }

    static func icon(for bundleID: String) -> NSImage? {
        entry(for: bundleID)?.icon
    }

    static func isInstalled(_ bundleID: String) -> Bool {
        entry(for: bundleID) != nil
    }

    private static func lookup(_ bundleID: String) -> Entry? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        return Entry(name: displayName(of: url), icon: NSWorkspace.shared.icon(forFile: url.path))
    }

    /// The name the Dock shows.
    ///
    /// Not `FileManager.displayName`, which keeps the extension for anyone who has "show all
    /// filename extensions" switched on, so every app came out as "Xcode.app". The order below
    /// is the Finder's: a localized display name if the bundle has one, otherwise the file
    /// name. `CFBundleName` is last because it is the short internal name, "Code" for the app
    /// everyone calls Visual Studio Code.
    private static func displayName(of url: URL) -> String {
        let bundle = Bundle(url: url)
        let localized = bundle?.localizedInfoDictionary?["CFBundleDisplayName"] as? String
        let display = bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
        let file = url.deletingPathExtension().lastPathComponent
        return localized ?? display ?? (file.isEmpty ? nil : file)
            ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? url.lastPathComponent
    }

    /// Pick an app rather than type its bundle identifier, which is the one thing about the
    /// old prompt editor nobody could be expected to know off the top of their head.
    static func chooseApplication() -> String? {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.prompt = "Choose"
        panel.message = "Pick the app this prompt should apply to."
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return Bundle(url: url)?.bundleIdentifier
    }
}
