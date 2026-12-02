import AppKit
import ApplicationServices
import CoreGraphics

/// Puts the finished text where the cursor is.
///
/// Preferred path is Accessibility: setting `kAXSelectedTextAttribute` inserts at the caret
/// (and replaces a selection) without touching the clipboard. `kAXValueAttribute` would work
/// too but replaces the whole field, which loses undo and breaks rich editors, so it is only
/// used for an empty field. Everything else falls back to a clipboard paste with restore.
enum TextInserter {
    enum Method: String {
        case accessibility = "Accessibility (at cursor)"
        case clipboard = "Clipboard paste (fallback)"
        case skipped = "Nothing to insert"
    }

    @discardableResult
    static func insert(_ text: String) -> Method {
        guard !text.isEmpty else { return .skipped }
        if insertViaAccessibility(text) { return .accessibility }
        pasteViaClipboard(text)
        return .clipboard
    }

    // MARK: - Accessibility

    private static func insertViaAccessibility(_ text: String) -> Bool {
        guard let app = NSWorkspace.shared.frontmostApplication else { return false }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(axApp, 0.35)

        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focusedRef, CFGetTypeID(focusedRef) == AXUIElementGetTypeID() else { return false }
        let focused = focusedRef as! AXUIElement

        let before = Snapshot(element: focused)

        if isSettable(focused, kAXSelectedTextAttribute),
           AXUIElementSetAttributeValue(focused, kAXSelectedTextAttribute as CFString, text as CFString) == .success,
           before.changed(element: focused) {
            return true
        }

        // Empty field: writing the value outright is safe and still keeps the clipboard clean.
        if before.text?.isEmpty == true, isSettable(focused, kAXValueAttribute),
           AXUIElementSetAttributeValue(focused, kAXValueAttribute as CFString, text as CFString) == .success,
           before.changed(element: focused) {
            return true
        }
        return false
    }

    /// Electron and Catalyst apps (WhatsApp among them) answer `.success` to an Accessibility
    /// write and then ignore it, so the write has to be read back. Elements that expose no
    /// AXValue are checked on AXNumberOfCharacters instead; one that exposes neither cannot
    /// be verified, and an unverifiable write counts as a failure so the paste path runs.
    private struct Snapshot {
        var text: String?
        var characters: Int?

        init(element: AXUIElement) {
            text = Self.read(element, kAXValueAttribute) as? String
            characters = Self.read(element, kAXNumberOfCharactersAttribute) as? Int
        }

        func changed(element: AXUIElement) -> Bool {
            let now = Snapshot(element: element)
            if text != nil || now.text != nil { return now.text != text }
            if let characters, let after = now.characters { return after != characters }
            return false
        }

        private static func read(_ element: AXUIElement, _ name: String) -> Any? {
            var ref: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, name as CFString, &ref) == .success else { return nil }
            return ref
        }
    }

    private static func isSettable(_ element: AXUIElement, _ attribute: String) -> Bool {
        var settable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(element, attribute as CFString, &settable) == .success else { return false }
        return settable.boolValue
    }

    // MARK: - Clipboard fallback

    private static func pasteViaClipboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        let snapshot = pasteboard.pasteboardItems?.map { item -> [NSPasteboard.PasteboardType: Data] in
            var copy: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) { copy[type] = data }
            }
            return copy
        } ?? []

        // Marked transient (nspasteboard.org) so clipboard managers such as Raycast skip it:
        // the user never copied this, and it used to fill their history with every paste.
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        markTransient(item)
        pasteboard.clearContents()
        pasteboard.writeObjects([item])
        // Give the receiving app a moment to see the new pasteboard generation.
        usleep(30_000)
        postCommandV()

        // The paste is asynchronous in the target app; restoring too early pastes the old
        // clipboard instead. 400 ms is slow enough for every app tried and invisible to the user.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            guard !snapshot.isEmpty else { return }
            pasteboard.clearContents()
            // Transient too: putting back what was there is not a new copy, and a history
            // that saw it would move the user's old item to the top as if copied again.
            pasteboard.writeObjects(snapshot.map { entry in
                let item = NSPasteboardItem()
                for (type, data) in entry { item.setData(data, forType: type) }
                markTransient(item)
                return item
            })
        }
    }

    private static func markTransient(_ item: NSPasteboardItem) {
        item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType"))
    }

    /// Real modifier events around the V, posted to the HID tap. Setting `.maskCommand` on a
    /// lone key event is enough for AppKit apps but not for Electron or Catalyst ones, which
    /// track the modifier state themselves and drop a paste that never saw Command go down.
    private static func postCommandV() {
        let command: CGKeyCode = 55
        let v: CGKeyCode = 9
        let source = CGEventSource(stateID: .combinedSessionState)

        func post(_ key: CGKeyCode, down: Bool, flags: CGEventFlags) {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down) else { return }
            event.flags = flags
            event.post(tap: .cghidEventTap)
            usleep(8_000)
        }

        post(command, down: true, flags: .maskCommand)
        post(v, down: true, flags: .maskCommand)
        post(v, down: false, flags: .maskCommand)
        post(command, down: false, flags: [])
    }
}
