import ApplicationServices
import CoreGraphics
import Foundation

/// Global dictation shortcuts, on a session event tap so the keystroke is swallowed instead
/// of typing a space into whatever has focus.
///
/// The shortcuts are a list the user edits in Settings (`Shortcut.saved`): keys with the
/// modifiers they need, and Fn on its own. Each one held is push to talk, a quick tap of it
/// latches the recording on until the next press, and adding Shift latches outright. Adding
/// Option switches the utterance from dictation to an instruction (Scribe); adding Command
/// instead drops the rewrite and types the words as spoken; adding both hands the words to the
/// LifeOS agent, which acts on the Mac and types nothing.
///
/// macOS ships "Select the previous input source" on ⌃Space and can put Fn (the globe key) on
/// emoji or dictation; if the system wins, turn those off in System Settings › Keyboard.
final class PushToTalk {
    /// What the held utterance is for.
    enum Mode {
        /// Transcribe, then rewrite for the app being typed into.
        case dictate
        /// Transcribe and insert, nothing else. One round trip fewer, and the fastest path
        /// there is.
        case raw
        /// The words are an instruction; what gets typed is the answer to it.
        case command
        /// The words are a task for the Mac ("put on Coldplay"): `life agente` carries it out
        /// and nothing is typed.
        case agent
    }

    static let cancelKeyCode: CGKeyCode = 53 // escape

    /// Return and the keypad's Enter: in a chat this is the moment the composer still holds
    /// the finished sentence and is about to be emptied.
    static let commitKeyCodes: Set<CGKeyCode> = [36, 76]

    /// Latched mode: the same chord plus Shift. Press to start, press again to stop. The flag
    /// says which of the two started the run, so the badge can show the lock.
    var onPress: (Mode, _ latched: Bool) -> Void = { _, _ in }
    var onRelease: () -> Void = {}
    var onCancel: () -> Void = {}
    var onCommit: () -> Void = {}
    /// A push-to-talk press turned out to be a tap, so the run keeps going hands free.
    var onLatch: () -> Void = {}

    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var isHeld = false
    /// True while the latched mode is running, so a key release does not end the utterance.
    private var isLatched = false
    /// When the chord went down, while it is still down. Shorter than `holdToTalk` is a tap,
    /// which latches; longer is push to talk, which the release ends. Both chords use it.
    private var pressedAt: CGEventTimestamp?
    private static let holdToTalk: CGEventTimestamp = 400_000_000 // ns

    /// The shortcut that started the current run, whose release or modifier ends it.
    private var active: Shortcut?
    private var shortcuts = Shortcut.saved
    private var shortcutsObserver: NSObjectProtocol?

    /// Fn is also half of Fn+arrow (Home, End), Fn+Backspace (forward delete) and Fn+F-keys.
    /// A run started by Fn waits this long before it begins, and another key inside the press
    /// calls it off, so those combos neither flash the badge nor play the start sound. 0.15 s
    /// was too short: a relaxed Fn+Backspace left the badge up for a moment (2026-11-26).
    private static let fnGrace: TimeInterval = 0.3
    private var fnIsDown = false
    /// Another key went down while Fn was held: Fn was a modifier, not the shortcut.
    private var fnInterrupted = false
    private var fnPendingStart: DispatchWorkItem?
    /// Fn went down while latched; the run stops on its release unless a combo intervened.
    private var fnStopPending = false

    /// True while Settings records a new shortcut, so the keys reach it untouched.
    static var isSuspended = false

    var isTrusted: Bool { AXIsProcessTrusted() }

    /// The system can drop a tap without telling us: after the reboot on 2026-11-23 Detta
    /// launched at login, held a tap reference, and no tap of ours was registered, so the
    /// hotkey stayed dead until a relaunch.
    var hasTap: Bool { tap != nil }

    var isAlive: Bool {
        guard let tap else { return false }
        return CFMachPortIsValid(tap) && CGEvent.tapIsEnabled(tap: tap)
    }

    /// Asks for Accessibility once; macOS shows the prompt only when it is not yet granted.
    @discardableResult
    func requestTrust() -> Bool {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    /// Returns false when Accessibility is missing, which is the only realistic failure.
    @discardableResult
    func start() -> Bool {
        guard tap == nil else { return true }
        if shortcutsObserver == nil {
            shortcutsObserver = NotificationCenter.default.addObserver(forName: Shortcut.didChange, object: nil, queue: .main) { [weak self] _ in
                self?.shortcuts = Shortcut.saved
            }
        }

        let mask = (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue)

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: CGEventMask(mask),
            callback: { proxy, type, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let listener = Unmanaged<PushToTalk>.fromOpaque(refcon).takeUnretainedValue()
                return listener.handle(proxy: proxy, type: type, event: event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        self.tap = tap
        self.runLoopSource = source
        return true
    }

    func stop() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let runLoopSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes) }
        tap = nil
        runLoopSource = nil
        isHeld = false
        isLatched = false
        pressedAt = nil
        active = nil
        fnPendingStart?.cancel()
        fnPendingStart = nil
        fnStopPending = false
    }

    private func latch() {
        isLatched = true
        DispatchQueue.main.async { self.onLatch() }
    }

    private static func mode(for extra: CGEventFlags) -> Mode {
        // Modifiers rather than separate chords: Option instructs, Command skips the rewrite,
        // and they compose. Shift latches, which is not a mode.
        switch (extra.contains(.maskAlternate), extra.contains(.maskCommand)) {
        case (true, true): return .agent
        case (true, false): return .command
        case (false, true): return .raw
        case (false, false): return .dictate
        }
    }

    private func begin(_ shortcut: Shortcut, extra: CGEventFlags, at time: CGEventTimestamp) {
        let mode = Self.mode(for: extra)
        let latched = extra.contains(.maskShift)
        isHeld = true
        isLatched = latched
        pressedAt = time
        active = shortcut
        DispatchQueue.main.async { self.onPress(mode, latched) }
    }

    private func end() {
        isHeld = false
        isLatched = false
        pressedAt = nil
        active = nil
        DispatchQueue.main.async { self.onRelease() }
    }

    /// The shortcut came up, or its modifier did. A quick press latches; a long one was push
    /// to talk and ends here. A Shift latch ends only on a long hold, meaning push to talk with
    /// Shift in the way.
    private func released(at time: CGEventTimestamp) {
        let pressedAt = self.pressedAt
        self.pressedAt = nil
        let quick = pressedAt.map { time &- $0 <= Self.holdToTalk } ?? true
        if isLatched {
            if pressedAt != nil, !quick { end() }
        } else if isHeld {
            quick ? latch() : end()
        }
    }

    private func cancelRun() {
        isHeld = false
        isLatched = false
        pressedAt = nil
        active = nil
        DispatchQueue.main.async { self.onCancel() }
    }

    private func handle(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        // The system disables a tap that blocks for too long; re-arm instead of dying silently.
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        if Self.isSuspended { return Unmanaged.passUnretained(event) }

        let code = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
        let flags = event.flags
        // A held key auto-repeats its keyDown. For a toggle that meant on, off, on, off, ten
        // times a second, each one starting or stopping the microphone.
        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0

        switch type {
        case .keyDown where isHeld && code == Self.cancelKeyCode:
            // Escape mid-utterance throws the recording away instead of inserting it.
            cancelRun()
            return nil

        case .keyDown:
            if let shortcut = shortcuts.first(where: { $0.matchesKeyDown(code: code, flags: flags) }) {
                guard !isRepeat else { return nil }
                if isLatched {
                    // Running hands free: any shortcut is the stop.
                    end()
                } else if !isHeld {
                    begin(shortcut, extra: shortcut.extra(flags), at: event.timestamp)
                }
                return nil // swallow: never type the key
            }
            if fnIsDown {
                fnInterrupted = true
                fnStopPending = false
                if let pending = fnPendingStart {
                    pending.cancel()
                    fnPendingStart = nil
                    pressedAt = nil
                    active = nil
                } else if active?.isFn == true, isHeld, !isLatched {
                    cancelRun()
                }
            }
            if Self.commitKeyCodes.contains(code) {
                // Called synchronously, unlike every other callback here, and that is the
                // point: this runs before the app receives the Return. Dispatching it would
                // read the composer after the app had already cleared it, which is nothing.
                onCommit()
            }
            return Unmanaged.passUnretained(event)

        case .keyUp where active.map { !$0.isFn && $0.keyCode == code } ?? false:
            released(at: event.timestamp)
            return nil

        case .flagsChanged where code == Shortcut.fnKeyCode:
            handleFn(down: flags.contains(.maskSecondaryFn), flags: flags, at: event.timestamp)
            return Unmanaged.passUnretained(event)

        case .flagsChanged where isHeld && !isLatched:
            // A required modifier let go before the key. Within a tap that is still a tap: a
            // quick press lifts both keys in either order.
            if let active, !active.isFn, !flags.intersection(Shortcut.modifierMask).isSuperset(of: active.modifiers) {
                released(at: event.timestamp)
            }
            return Unmanaged.passUnretained(event)

        default:
            return Unmanaged.passUnretained(event)
        }
    }

    private func handleFn(down: Bool, flags: CGEventFlags, at time: CGEventTimestamp) {
        if down {
            fnIsDown = true
            fnInterrupted = false
            guard shortcuts.contains(.fn) else { return }
            if isLatched {
                fnStopPending = true
                return
            }
            guard !isHeld, fnPendingStart == nil else { return }
            let extra = flags.intersection(Shortcut.modifierMask)
            pressedAt = time
            active = .fn
            let start = DispatchWorkItem { [weak self] in
                guard let self, self.fnPendingStart != nil else { return }
                self.fnPendingStart = nil
                let pressedAt = self.pressedAt ?? time
                self.begin(.fn, extra: extra, at: pressedAt)
            }
            fnPendingStart = start
            // On the main queue, where the tap callback runs too, so the two never race.
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.fnGrace, execute: start)
            return
        }

        fnIsDown = false
        if fnStopPending {
            fnStopPending = false
            if !fnInterrupted, isLatched { end() }
            return
        }
        guard active?.isFn == true else { return }
        if let pending = fnPendingStart {
            // Lifted inside the grace period with nothing else pressed: a tap, so start now
            // and latch.
            pending.cancel()
            fnPendingStart = nil
            begin(.fn, extra: flags.intersection(Shortcut.modifierMask), at: pressedAt ?? time)
            pressedAt = nil
            if !isLatched { latch() }
            return
        }
        released(at: time)
    }
}
