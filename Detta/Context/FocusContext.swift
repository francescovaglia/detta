import AppKit
import ApplicationServices
import NaturalLanguage

/// What the frontmost app can tell us about where the dictated text is going.
/// Pure Accessibility reads, safe off the main thread: the capture runs on a background
/// task while the user is still speaking, so a slow app never stalls the indicator.
struct FocusContext: Sendable {
    var bundleID: String
    var appName: String
    var selectedText: String?
    var surroundingText: String?
    var url: String?
    /// Which read produced `surroundingText`, and what had focus. Shown in Settings so a
    /// blank context says why instead of just saying nothing.
    var source: Source = .none
    var focusedRole: String?

    enum Source: String, Sendable {
        case selection = "selected text"
        case fieldValue = "field value"
        case fieldContents = "field contents"
        case pageText = "page text"
        case windowText = "window text"
        case none = "none"
    }

    /// The snippet handed to the LLM. Selection wins over the field, which wins over the
    /// page: the suffix is kept, so in a chat it is the most recent messages.
    var snippet: String? {
        let text = [selectedText, surroundingText]
            .compactMap { $0 }
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard let text else { return nil }
        return Self.clipped(text, to: Capture.maxSnippet)
    }

    /// The material a Scribe instruction works on, which is a different job from the spelling
    /// hint a dictation needs: here the text *is* the input, so it gets a wider budget.
    var material: String? {
        guard let text = [selectedText, surroundingText]
            .compactMap({ $0 })
            .first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        else { return nil }
        return Self.clipped(text, to: Capture.maxMaterial)
    }

    /// The language of that material, detected on device, in English ("Spanish").
    ///
    /// Told to the model outright rather than left to it: asked in Italian to answer a Spanish
    /// email, gpt-oss-120b replied in Italian even with the rule spelled out in the system
    /// prompt. The instruction's own language is a strong pull, and this is the counterweight.
    /// Nil below the confidence bar, which is the honest answer for a short or mixed snippet.
    var materialLanguage: String? {
        // The selection first, then what is around it: one selected line is often too short to
        // call, and the thread it sits in answers the same question.
        for text in [material, surroundingText].compactMap({ $0 }) where text.count >= 40 {
            if let name = Self.languageName(of: text) { return name }
        }
        return nil
    }

    /// The English name of the language `text` is written in, or nil when the call is not
    /// confident. Named in English because that is how the prompts state it to the model.
    static func languageName(of text: String) -> String? {
        let languages = languageNames(of: text, above: 0.6)
        return languages.count == 1 ? languages[0] : nil
    }

    /// The ISO code of a language other than `pinned` that holds at least a tenth of `text`.
    ///
    /// The tell of a transcriber pinned to the wrong language: English spoken with Italian
    /// pinned came out "Non esitate a contact me again if needed", which reads 16% English,
    /// while genuine Italian with English jargon ("ho fatto il deploy su staging") reads
    /// 99.99% Italian. So a tenth separates the two.
    static func strayLanguage(in text: String, pinned: String) -> String? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        return recognizer.languageHypotheses(withMaximum: 3)
            .filter { $0.key.rawValue != pinned && $0.value >= 0.1 }
            .max { $0.value < $1.value }?
            .key.rawValue
    }

    /// Every language holding at least `share` of the recognizer's confidence, most likely
    /// first. Two names back means the text mixes them.
    static func languageNames(of text: String, above share: Double) -> [String] {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        let english = Locale(identifier: "en_US")
        return recognizer.languageHypotheses(withMaximum: 3)
            .filter { $0.value >= share }
            .sorted { $0.value > $1.value }
            .compactMap { english.localizedString(forLanguageCode: $0.key.rawValue) }
    }

    /// Over budget: keep both ends. The head holds the chrome that carries names (a chat
    /// sidebar, a thread subject); the tail holds what was just said. The middle is the part
    /// nobody needs to spell correctly.
    static func clipped(_ text: String, to limit: Int) -> String {
        guard text.count > limit else { return text }
        let head = limit / 3
        let tail = limit - head
        return String(text.prefix(head)) + "\n…\n" + String(text.suffix(tail))
    }

    enum Capture {
        static let maxSnippet = 3_000
        static let maxMaterial = 8_000
        static let maxCollected = 12_000
        /// AX calls block on the target app's run loop; keep the ceiling low.
        static let messagingTimeout: Float = 0.2
        /// A page is thousands of nodes, so the real bound is wall clock, not a node count.
        /// This runs on a background task while the user is still speaking.
        static let budget: TimeInterval = 0.4
        /// Below this, a Scribe read is not material: it is the couple of words the user has
        /// already typed into the composer. Measured on a Mail reply: the compose body gave
        /// back the draft line and the Italian attribution, while the Spanish mail being
        /// answered was sitting in the same window, 11549 characters of it.
        static let thinMaterial = 400
        /// Scribe cannot answer an email it never read, so a slow window is worth waiting for.
        /// Still bounded: the instruction takes a couple of seconds to say, and this runs
        /// during them.
        static let deepBudget: TimeInterval = 1.5
        static let maxNodes = 6_000
        /// Cap for finding one element (the web area), which sits near the top of the tree.
        static let maxSearchNodes = 400
    }

    /// `deep` is for Scribe: it keeps looking past the focused element, because the material
    /// an instruction acts on is usually not in the field being typed into. A reply composer
    /// is empty by definition, and the mail it answers is elsewhere in the same window.
    static func current(deep: Bool = false) -> FocusContext? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              let bundleID = app.bundleIdentifier else { return nil }

        var context = FocusContext(
            bundleID: bundleID,
            appName: app.localizedName ?? bundleID,
            selectedText: nil,
            surroundingText: nil,
            url: nil
        )

        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(axApp, Capture.messagingTimeout)

        let focused = child(axApp, kAXFocusedUIElementAttribute)
        let window = child(axApp, kAXFocusedWindowAttribute)
        let webArea = window.flatMap { firstWebArea(in: $0) }

        if let focused {
            context.focusedRole = string(focused, kAXRoleAttribute)
            context.selectedText = nonEmpty(string(focused, kAXSelectedTextAttribute))
            if context.selectedText != nil { context.source = .selection }

            context.surroundingText = nonEmpty(string(focused, kAXValueAttribute))
            if context.surroundingText != nil, context.source == .none { context.source = .fieldValue }

            // A contenteditable (WhatsApp Web, Gmail, Notion) exposes no AXValue of its own:
            // the text lives in descendant AXStaticText nodes. This is why browsers used to
            // report "context read: nothing" while the URL came through fine.
            if context.surroundingText == nil {
                context.surroundingText = nonEmpty(collectText(from: focused, budget: deep ? Capture.deepBudget : Capture.budget))
                if context.surroundingText != nil, context.source == .none { context.source = .fieldContents }
            }
        }

        // Still nothing, but we are on a web page: the page body is the conversation or the
        // document being written into, which is exactly the context worth having.
        if context.surroundingText == nil, let webArea {
            context.surroundingText = nonEmpty(collectText(from: webArea, budget: deep ? Capture.deepBudget : Capture.budget))
            if context.surroundingText != nil, context.source == .none { context.source = .pageText }
        }

        // Only for Scribe: the whole front window, when the focused element gave nothing or
        // gave too little to be what the instruction is about. Expensive and noisy (toolbars,
        // sidebars, message lists), which is why an ordinary dictation never pays for it, and
        // why it has to actually win on length before it is used.
        if deep, (context.surroundingText?.count ?? 0) < Capture.thinMaterial, let window {
            let wide = nonEmpty(collectText(from: window, budget: Capture.deepBudget))
            if let wide, wide.count > (context.surroundingText?.count ?? 0) {
                context.surroundingText = wide
                if context.source != .selection { context.source = .windowText }
            }
        }

        context.url = webArea.flatMap { url(of: $0) } ?? window.flatMap { nonEmpty(string($0, kAXDocumentAttribute)) }
        return context
    }

    // MARK: - Accessibility plumbing

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return value
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    private static func string(_ element: AXUIElement, _ name: String) -> String? {
        attribute(element, name) as? String
    }

    private static func child(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = attribute(element, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private static func children(_ element: AXUIElement) -> [AXUIElement] {
        guard let value = attribute(element, kAXChildrenAttribute) as? [AnyObject] else { return [] }
        return value.compactMap { item in
            CFGetTypeID(item) == AXUIElementGetTypeID() ? (item as! AXUIElement) : nil
        }
    }

    private static func url(of webArea: AXUIElement) -> String? {
        (attribute(webArea, kAXURLAttribute) as? URL)?.absoluteString
    }

    /// Bounded breadth-first walk. A real DOM is far too deep to search exhaustively, and
    /// every step is an IPC round trip into another process.
    private static func firstWebArea(in root: AXUIElement) -> AXUIElement? {
        var queue = [root]
        var visited = 0
        while !queue.isEmpty, visited < Capture.maxSearchNodes {
            let element = queue.removeFirst()
            visited += 1
            if string(element, kAXRoleAttribute) == "AXWebArea" { return element }
            queue.append(contentsOf: children(element))
        }
        return nil
    }

    /// Depth-first, so the text comes out in reading order rather than by tree level: a
    /// breadth-first pass spends its budget on empty containers and never reaches the leaves
    /// that actually carry text. Bounded by a deadline because every step is an IPC call.
    static func collectText(from root: AXUIElement, budget: TimeInterval = Capture.budget) -> String? {
        var pieces: [String] = []
        var total = 0
        var visited = 0
        let deadline = Date().addingTimeInterval(budget)

        func walk(_ element: AXUIElement) {
            guard total < Capture.maxCollected, visited < Capture.maxNodes, Date() < deadline else { return }
            visited += 1

            if let text = nonEmpty(string(element, kAXValueAttribute)), text != pieces.last {
                pieces.append(text)
                total += text.count
            }
            for child in children(element) { walk(child) }
        }
        walk(root)

        return pieces.isEmpty ? nil : pieces.joined(separator: "\n")
    }
}
