import AVFoundation
import AppKit
import Combine
import SwiftUI

@main
enum Detta {
    @MainActor private static var delegate: AppDelegate?

    @MainActor
    static func main() {
        let delegate = AppDelegate()
        Detta.delegate = delegate // NSApplication only holds the delegate weakly
        let app = NSApplication.shared
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

/// AppKit owns the shell: a status item and one settings window. SwiftUI's `MenuBarExtra`
/// and `Settings` scenes gave no way to tell a missing status item from a silent no-op, and
/// this app has no other windows to justify the scene lifecycle.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let dictation = DictationController.shared
    private var statusItem: NSStatusItem?
    private var settings: SettingsWindowController?
    private var indicator: RecordingIndicator?
    private var cancellables = Set<AnyCancellable>()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // An .accessory app never shows a menu bar, but NSApplication still dispatches key
        // equivalents through NSApp.mainMenu. Without this there is no Edit menu, and no ⌘V
        // in any text field of the settings window.
        NSApp.mainMenu = Self.makeMainMenu()

        // Ask now rather than at the first recording: until something requests it, the app
        // does not even appear in System Settings › Privacy & Security › Microphone.
        AVCaptureDevice.requestAccess(for: .audio) { _ in }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = NSImage(systemSymbolName: "mic", accessibilityDescription: "Detta")
        item.button?.image?.isTemplate = true
        statusItem = item
        rebuildMenu()

        dictation.$phase
            .receive(on: RunLoop.main)
            .sink { [weak self] phase in self?.apply(phase) }
            .store(in: &cancellables)

        dictation.$styleFailure
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.rebuildMenu() }
            .store(in: &cancellables)

        dictation.$lastLearning
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.rebuildMenu() }
            .store(in: &cancellables)

        dictation.$recent
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.rebuildMenu() }
            .store(in: &cancellables)

        indicator = RecordingIndicator(dictation: dictation)
        dictation.startListeningForHotkey()

        // On the very first launch a single menu bar glyph is easy to miss, and the settings
        // hold the permissions and the optional keys. Only once: without a key Detta still
        // dictates, so opening them on every launch would be nagging.
        if !UserDefaults.standard.bool(forKey: "didOpenSettingsOnce") {
            UserDefaults.standard.set(true, forKey: "didOpenSettingsOnce")
            showSettings(nil)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        dictation.stopListeningForHotkey()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showSettings(nil)
        return true
    }


    // MARK: - Main menu

    private static func makeMainMenu() -> NSMenu {
        let main = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Settings…", action: #selector(AppDelegate.showSettings(_:)), keyEquivalent: ",")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Detta", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)

        return main
    }

    // MARK: - Status item

    private func apply(_ phase: DictationController.Phase) {
        statusItem?.button?.image = NSImage(
            systemSymbolName: phase.symbolName,
            accessibilityDescription: phase.accessibilityLabel
        )
        statusItem?.button?.image?.isTemplate = true
        rebuildMenu()
    }

    private func rebuildMenu() {
        let menu = NSMenu()
        // Idle has no title: the shortcuts are in Settings, and a line of them on every open
        // was the widest thing in the menu.
        if let title = dictation.phase.menuTitle { menu.addItem(disabled(title)) }

        if case .failed(let message) = dictation.phase {
            menu.addItem(disabled(message))
            if !dictation.isHotkeyActive {
                menu.addItem(action("Open Accessibility Settings…", #selector(openAccessibilitySettings)))
            }
            menu.addItem(action("Dismiss", #selector(dismissError)))
        }

        if let failure = dictation.styleFailure {
            menu.addItem(.separator())
            menu.addItem(disabled("Style pass failing"))
            menu.addItem(disabled(failure))
        }

        addLearning(to: menu)

        menu.addItem(.separator())
        if !dictation.recent.isEmpty {
            let recent = NSMenu()
            for (index, text) in dictation.recent.enumerated() {
                let flat = text.replacingOccurrences(of: "\n", with: " ")
                let title = flat.count > 60 ? String(flat.prefix(59)) + "…" : flat
                let item = NSMenuItem(title: title, action: #selector(copyRecent(_:)), keyEquivalent: "")
                item.target = self
                item.tag = index
                item.toolTip = text
                recent.addItem(item)
            }
            let parent = NSMenuItem(title: "Recent", action: nil, keyEquivalent: "")
            parent.submenu = recent
            menu.addItem(parent)
        }
        menu.addItem(action("Settings…", #selector(showSettings(_:)), key: ","))
        menu.addItem(.separator())
        menu.addItem(action("Quit Detta", #selector(quit), key: "q"))

        while menu.items.first?.isSeparatorItem == true { menu.removeItem(at: 0) }
        statusItem?.menu = menu
    }

    /// The badge that announces a learned word lasts three and a half seconds and only shows
    /// up when nothing is being dictated, so it is easy to miss and impossible to go back to.
    /// This is the copy that stays put, and it says why nothing was learned as well as what
    /// was, because "it did not work" and "it read the field and decided no" look identical
    /// from outside.
    private func addLearning(to menu: NSMenu) {
        guard let learning = dictation.lastLearning else { return }
        menu.addItem(.separator())

        let clock = DateFormatter()
        clock.dateFormat = "HH:mm"
        menu.addItem(disabled("Last correction, \(clock.string(from: learning.at))"))

        if !learning.learned.isEmpty {
            menu.addItem(disabled("Learned: \(learning.learned.joined(separator: ", "))"))
            return
        }
        if learning.outcomes.isEmpty {
            // No pair came out of the diff at all, so name the read: it is the usual culprit.
            menu.addItem(disabled("Nothing learned, \(learning.trigger)"))
            return
        }
        for outcome in learning.outcomes.prefix(3) {
            menu.addItem(disabled("\(outcome.heard) → \(outcome.corrected): \(outcome.verdict)"))
        }
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func action(_ title: String, _ selector: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: key)
        item.target = self
        return item
    }

    // MARK: - Actions

    @objc func showSettings(_ sender: Any?) {
        if settings == nil { settings = SettingsWindowController(dictation: dictation) }
        NSApp.activate(ignoringOtherApps: true)
        settings?.showWindow(nil)
    }

    @objc private func openAccessibilitySettings() {
        let pane = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        NSWorkspace.shared.open(URL(string: pane)!)
    }

    @objc private func dismissError() { dictation.clearError() }

    /// A deliberate copy, so unlike the paste fallback it is meant to land in clipboard history.
    @objc private func copyRecent(_ sender: NSMenuItem) {
        guard dictation.recent.indices.contains(sender.tag) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(dictation.recent[sender.tag], forType: .string)
    }

    @objc private func quit() { NSApp.terminate(nil) }
}

extension DictationController.Phase {
    var symbolName: String {
        switch self {
        case .idle: return "mic"
        case .recording: return "mic.fill"
        case .thinking: return "waveform"
        case .failed: return "exclamationmark.triangle"
        }
    }

    var menuTitle: String? {
        switch self {
        case .idle: return nil
        case .recording: return "Listening…"
        case .thinking: return "Transcribing…"
        case .failed: return "Dictation failed"
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .idle: return "Detta, ready"
        case .recording: return "Detta, listening"
        case .thinking: return "Detta, transcribing"
        case .failed: return "Detta, error"
        }
    }
}
