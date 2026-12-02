import CoreGraphics
import Foundation

/// One way to start a dictation: a key with the modifiers it needs, or Fn on its own.
///
/// Whatever modifiers come on top of the required ones choose the mode, as they always did:
/// Option instructs, Command skips the rewrite, Shift latches. So ⌃⌥Space is Scribe on the
/// ⌃Space shortcut and ⌥Fn is Scribe on the Fn one.
struct Shortcut: Hashable, Identifiable {
    /// Nil means Fn alone.
    var keyCode: CGKeyCode?
    /// Only control, option, command and shift; Fn is a shortcut, not a modifier.
    var modifiers: CGEventFlags
    /// The key as printed on the keyboard, captured when recorded ("Space", "K", "F5").
    var keyName: String

    var id: String { stored }

    // Equal on what is pressed, not on how it was labelled when recorded.
    static func == (a: Shortcut, b: Shortcut) -> Bool {
        a.keyCode == b.keyCode && a.modifiers.rawValue == b.modifiers.rawValue
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(keyCode)
        hasher.combine(modifiers.rawValue)
    }

    static let fn = Shortcut(keyCode: nil, modifiers: [], keyName: "fn")
    static let controlSpace = Shortcut(keyCode: 49, modifiers: .maskControl, keyName: "Space")
    static let defaults = [controlSpace]

    static let modifierMask: CGEventFlags = [.maskControl, .maskAlternate, .maskCommand, .maskShift]
    /// kVK_Function: the flagsChanged event Fn sends, alone or as the globe key.
    static let fnKeyCode: CGKeyCode = 63

    var isFn: Bool { keyCode == nil }

    var label: String {
        if isFn { return "fn" }
        var text = ""
        if modifiers.contains(.maskControl) { text += "⌃" }
        if modifiers.contains(.maskAlternate) { text += "⌥" }
        if modifiers.contains(.maskShift) { text += "⇧" }
        if modifiers.contains(.maskCommand) { text += "⌘" }
        return text + keyName
    }

    /// The modifiers on top of the required ones, which pick the mode.
    func extra(_ flags: CGEventFlags) -> CGEventFlags {
        CGEventFlags(rawValue: flags.intersection(Self.modifierMask).rawValue & ~modifiers.rawValue)
    }

    func matchesKeyDown(code: CGKeyCode, flags: CGEventFlags) -> Bool {
        guard let keyCode, code == keyCode else { return false }
        return flags.intersection(Self.modifierMask).isSuperset(of: modifiers)
    }

    /// A plain letter or digit would steal typing, so a recorded key needs Control, Option or
    /// Command, unless it is a function key, which types nothing on its own.
    static func isAcceptable(code: CGKeyCode, modifiers: CGEventFlags) -> Bool {
        functionKeyCodes.contains(code) || !modifiers.intersection([.maskControl, .maskAlternate, .maskCommand]).isEmpty
    }

    /// F1 to F20, in order.
    static let functionKeyOrder: [CGKeyCode] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90]
    static let functionKeyCodes = Set(functionKeyOrder)

    // MARK: - Storage

    /// "fn", or "<modifier flags>:<key code>:<key name>".
    var stored: String {
        guard let keyCode else { return "fn" }
        return "\(modifiers.rawValue):\(keyCode):\(keyName)"
    }

    init(keyCode: CGKeyCode?, modifiers: CGEventFlags, keyName: String) {
        self.keyCode = keyCode
        self.modifiers = modifiers.intersection(Self.modifierMask)
        self.keyName = keyName
    }

    init?(stored: String) {
        if stored == "fn" { self = .fn; return }
        let parts = stored.split(separator: ":", maxSplits: 2).map(String.init)
        guard parts.count == 3, let flags = UInt64(parts[0]), let code = UInt16(parts[1]) else { return nil }
        self.init(keyCode: code, modifiers: CGEventFlags(rawValue: flags), keyName: parts[2])
    }

    static let defaultsKey = "shortcuts"

    /// Read on every key event through `PushToTalk`'s cache, written by Settings.
    static var saved: [Shortcut] {
        get {
            guard let raw = UserDefaults.standard.stringArray(forKey: defaultsKey) else { return defaults }
            return raw.compactMap(Shortcut.init(stored:))
        }
        set {
            UserDefaults.standard.set(newValue.map(\.stored), forKey: defaultsKey)
            NotificationCenter.default.post(name: didChange, object: nil)
        }
    }

    static let didChange = Notification.Name("io.tild.detta.shortcutsChanged")
}
