import AppKit
import Combine
import QuartzCore
import SwiftUI

/// A floating capsule near the bottom of the active screen: the only visible sign that
/// dictation is running, and between dictations what the agent is doing. It always opens in
/// the same place, so it is found without looking for it. It must never take focus, or the
/// text would land in the wrong app.
@MainActor
final class RecordingIndicator {

    private let panel: IndicatorPanel
    private let model = IndicatorModel()
    private var cancellables = Set<AnyCancellable>()
    private var hideWorkItem: DispatchWorkItem?
    /// The dictation's phase. The model keeps the last visible one while the badge closes.
    private var phase: DictationController.Phase = .idle

    init(dictation: DictationController) {
        panel = IndicatorPanel(content: IndicatorView(model: model))

        // No `receive(on:)` hop. Both publishers already fire on the main actor, the phase
        // from `DictationController` and the level from `AudioCapture`'s own main-queue
        // dispatch, so a scheduler only buys a wasted run loop turn in front of the badge.
        dictation.$phase
            .sink { [weak self] phase in MainActor.assumeIsolated { self?.apply(phase) } }
            .store(in: &cancellables)

        dictation.$level
            .sink { [weak self] level in MainActor.assumeIsolated { self?.model.level = level } }
            .store(in: &cancellables)

        dictation.$liveText
            .sink { [weak self] text in MainActor.assumeIsolated { self?.model.live = text } }
            .store(in: &cancellables)

        dictation.$mode
            .sink { [weak self] mode in MainActor.assumeIsolated { self?.model.mode = mode } }
            .store(in: &cancellables)

        dictation.$isLatched
            .sink { [weak self] latched in MainActor.assumeIsolated { self?.model.latched = latched } }
            .store(in: &cancellables)

        // Opens and closes the badge on demand, with nothing recorded and no key pressed, so
        // its animation can be screen-recorded and checked frame by frame:
        //   swift -e 'import Foundation; DistributedNotificationCenter.default().postNotificationName(.init("io.tild.detta.debug.indicator"), object: nil, userInfo: nil, deliverImmediately: true)'
        DistributedNotificationCenter.default().addObserver(
            forName: .init("io.tild.detta.debug.indicator"), object: nil, queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self else { return }
                // With a "reply" in userInfo it shows the agent's answer badge instead.
                if let reply = note.userInfo?["reply"] as? String {
                    self.applyAgent(.done(reply))
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4) { self.applyAgent(nil) }
                    return
                }
                // With a "live" in userInfo it shows that as Parakeet's running transcript.
                self.model.live = note.userInfo?["live"] as? String
                self.model.latched = true
                self.apply(.recording)
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                    self.apply(.idle)
                    self.model.latched = false
                    self.model.live = nil
                }
            }
        }

        dictation.$lastLearning
            .sink { [weak self] report in MainActor.assumeIsolated { self?.announce(report) } }
            .store(in: &cancellables)

        dictation.$agent
            .sink { [weak self] state in MainActor.assumeIsolated { self?.applyAgent(state) } }
            .store(in: &cancellables)

        dictation.$agentPoint
            .sink { point in MainActor.assumeIsolated { if let point { AgentCursor.shared.point(at: point) } } }
            .store(in: &cancellables)

        // Both panels, open or not: a panel left behind on one Space is put back on all of them
        // as soon as you arrive somewhere else, before the next dictation needs it.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { NSApp.windows.forEach { $0.rejoinAllSpacesIfStranded() } }
        }
    }

    /// The agent owns the badge only while no dictation does: "Listening" always wins, and the
    /// agent's line comes back once the dictation is over.
    private func applyAgent(_ state: DictationController.AgentState?) {
        model.agent = state
        AgentCursor.shared.show(state)
        guard phase == .idle else { return }
        refreshAgentBadge()
    }

    private func refreshAgentBadge() {
        hideWorkItem?.cancel()
        model.showsAgent = model.agent != nil
        if case .failed = model.agent { panel.tint = .systemOrange } else { panel.tint = nil }
        model.agent == nil ? hide(after: 0.08) : show()
    }

    private func apply(_ phase: DictationController.Phase) {
        hideWorkItem?.cancel()
        model.learned = []
        self.phase = phase
        // Idle is not shown, only closed on: switching the label to "Ready" resized the
        // capsule in the middle of its closing animation.
        if phase != .idle {
            model.phase = phase
            model.showsAgent = false
        } else if model.agent != nil {
            refreshAgentBadge()
            return
        }

        // Tint carries meaning, so only failure gets one. A tint on every state is decoration
        // and stops reading as a signal.
        if case .failed = phase {
            panel.tint = .systemOrange
        } else {
            panel.tint = nil
        }

        switch phase {
        case .recording, .thinking:
            show()
        case .idle:
            hide(after: 0.08)
        case .failed:
            show()
            hide(after: 4)
        }
    }

    /// Says out loud that a correction went into the vocabulary.
    ///
    /// Without this the only evidence was the Activity tab, which answers the question only if
    /// you already thought to ask it. The learner runs up to 20 seconds behind the dictation it
    /// belongs to, so this is often the first sign that anything happened at all.
    private func announce(_ report: CorrectionLearner.Report?) {
        guard let report, !report.learned.isEmpty else { return }
        // A dictation in flight owns the badge, and overwriting "Listening" with a toast would
        // be worse than being quiet. The Activity tab still has the record either way.
        guard phase == .idle, model.agent == nil else { return }

        hideWorkItem?.cancel()
        model.learned = report.learned
        Feedback.playLearned()
        show()
        hide(after: 3.5)
    }

    private func show() {
        panel.present()
        // Ordering a window front only queues the change; it reaches the screen on the next
        // run loop turn, which here is behind a synchronous `AVAudioEngine.start()`. That is
        // 40 ms on the built-in mic but 273 ms on a USB webcam, and the user sees every one of
        // them as the badge being late. Flushing pushes the badge out now.
        CATransaction.flush()
    }

    private func hide(after delay: TimeInterval) {
        let work = DispatchWorkItem { [weak self] in
            self?.panel.dismiss { self?.model.learned = [] }
        }
        hideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
}

// MARK: - Panel

/// The glass is an `NSGlassEffectView`, not SwiftUI's `.glassEffect` modifier.
///
/// Liquid Glass refracts what is behind it. Inside a borderless transparent panel floating
/// over another application there is nothing behind it *in the same window*, so the SwiftUI
/// modifier had nothing to sample and rendered as a flat translucent pill. `NSGlassEffectView`
/// is the window-chrome path: it samples through the window onto the desktop underneath, which
/// is what makes it read as glass rather than as a material.
private final class IndicatorPanel: NSPanel {
    private let glass = NSGlassEffectView()
    private let hosting: SizingHostingView<IndicatorView>
    private var glassWidth: NSLayoutConstraint!
    private var glassHeight: NSLayoutConstraint!

    /// The window is a fixed transparent stage wider than any label; the capsule sits centred
    /// on its bottom edge and is sized to its content inside it. Resizing the window to the
    /// content made the capsule lag behind it and come out clipped.
    private static let stage = NSSize(width: 640, height: 120)
    /// Room under the capsule for the glass's own shadow.
    private static let inset: CGFloat = 30
    private static let dotSize: CGFloat = 8

    private var isClosing = false

    var tint: NSColor? {
        get { glass.tintColor }
        set { glass.tintColor = newValue }
    }

    init(content: IndicatorView) {
        let hosting = SizingHostingView(rootView: content)
        self.hosting = hosting

        super.init(
            contentRect: NSRect(origin: .zero, size: Self.stage),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .statusBar
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        hosting.sizingOptions = [.intrinsicContentSize]
        hosting.wantsLayer = true
        hosting.onResize = { [weak self] in self?.fitContent() }

        let container = LayoutReportingView()
        container.wantsLayer = true
        glass.style = .regular
        glass.wantsLayer = true
        glass.contentView = hosting
        glass.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(glass)
        // Sized explicitly: the glass does not take its size from its content view.
        glassWidth = glass.widthAnchor.constraint(equalToConstant: 200)
        glassHeight = glass.heightAnchor.constraint(equalToConstant: 42)
        NSLayoutConstraint.activate([
            glass.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            glass.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -Self.inset),
            glassWidth,
            glassHeight,
        ])
        contentView = container

        // The capsule's edge: a hairline with a soft shadow, drawn here rather than by the
        // window. The window shadow can only be switched on or off, so it popped in once the
        // capsule had opened; this one follows the same animated path as the glass.
        edge.fillColor = nil
        edge.strokeColor = NSColor.black.withAlphaComponent(0.22).cgColor
        edge.lineWidth = 0.5
        edge.shadowColor = NSColor.black.cgColor
        edge.shadowOpacity = 0.45
        edge.shadowRadius = 6
        edge.shadowOffset = CGSize(width: 0, height: -1.5)
        container.layer?.addSublayer(edge)
        // After every layout, not when the size is set: the glass's frame only settles once
        // layout has run, and an edge sized earlier sat off to one side of it.
        container.onLayout = { [weak self] in self?.alignEdge() }
    }

    /// Checks, a moment after opening, that the window server is really drawing the badge,
    /// and puts it back if not. Logged, so `runs.jsonl` shows whether the Spaces fix holds or
    /// the badge still goes missing some other way.
    private func verifyOnScreen() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, self.isVisible, !self.isClosing,
                  !self.occlusionState.contains(.visible) else { return }
            RunLog.append([
                "event": "indicator not visible",
                "at": ISO8601DateFormatter().string(from: Date()),
                "onActiveSpace": self.isOnActiveSpace,
                "screen": self.screen?.localizedName ?? "none",
                "frame": NSStringFromRect(self.frame),
            ])
            self.rejoinAllSpacesIfStranded()
            self.orderFrontRegardless()
        }
    }

    private func alignEdge() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        edge.frame = glass.frame
        if edge.animation(forKey: "reveal") == nil {
            edge.path = Self.shapes(in: glass.bounds.size).full
        }
        CATransaction.commit()
    }

    private let edge = CAShapeLayer()

    /// Never key, never main: the app that receives the dictated text must keep focus.
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Matches the capsule to the label. Called again whenever SwiftUI lays out a new one.
    private func fitContent() {
        let size = hosting.intrinsicContentSize
        // SwiftUI reports a size while the panel is still being built, before these exist.
        guard let glassWidth, let glassHeight, size.width > 0, size.height > 0 else { return }
        glassWidth.constant = size.width
        glassHeight.constant = size.height
        // A capsule is a rounded rect whose radius is half its height.
        glass.cornerRadius = size.height / 2
        contentView?.layoutSubtreeIfNeeded()
        alignEdge()
    }

    // MARK: Open and close

    /// Opens like a camera pill: a dot grows into a circle, the circle stretches sideways into
    /// the capsule, and the label fades in.
    ///
    /// The capsule is drawn at full size from the first frame and revealed through an
    /// animated mask, so the glass is never relaid out mid-animation and the whole thing runs
    /// in the render server.
    func present() {
        if isVisible, !isClosing {
            // AppKit's own flag is not proof: on 2026-10-18 the badge stayed "visible" while
            // the window server drew it nowhere, so every later dictation returned here and
            // showed nothing. Only a window that is really on screen counts as open.
            if occlusionState.contains(.visible) { return }
            RunLog.append([
                "event": "indicator stuck: visible but not drawn",
                "at": ISO8601DateFormatter().string(from: Date()),
                "onActiveSpace": isOnActiveSpace,
                "screen": screen?.localizedName ?? "none",
                "mask": glass.layer?.mask != nil,
                "frame": NSStringFromRect(frame),
            ])
            orderOut(nil)
        }
        isClosing = false
        edge.removeAllAnimations()
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main,
              let layer = glass.layer, let content = hosting.layer else { return }
        let visible = screen.visibleFrame
        setFrame(NSRect(
            x: visible.midX - Self.stage.width / 2, y: visible.minY + 96 - Self.inset,
            width: Self.stage.width, height: Self.stage.height
        ), display: false)
        fitContent()

        let shapes = Self.shapes(in: glass.bounds.size)
        let mask = CAShapeLayer()
        mask.frame = glass.bounds
        mask.path = shapes.full
        layer.mask = mask
        if rejoinAllSpacesIfStranded() {
            RunLog.append([
                "event": "indicator rejoined all spaces",
                "at": ISO8601DateFormatter().string(from: Date()),
                "screen": screen.localizedName,
            ])
        }
        orderFrontRegardless()
        verifyOnScreen()

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            guard let self, !self.isClosing else { return }
            // Unmasked once open, so a longer label is never cut by an old mask.
            self.glass.layer?.mask = nil
        }
        let reveal = CAKeyframeAnimation(keyPath: "path")
        reveal.values = [shapes.dot, shapes.circle, shapes.full]
        reveal.keyTimes = [0, 0.4, 1]
        reveal.timingFunctions = [
            CAMediaTimingFunction(controlPoints: 0.2, 0, 0, 1),
            CAMediaTimingFunction(controlPoints: 0.3, 0, 0, 1),
        ]
        reveal.duration = 0.2
        mask.add(reveal, forKey: "reveal")
        edge.add(reveal, forKey: "reveal")

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.beginTime = CACurrentMediaTime() + 0.12
        fade.duration = 0.08
        fade.fillMode = .backwards
        content.opacity = 1
        content.add(fade, forKey: "fade")
        CATransaction.commit()
    }

    /// The same path backwards: the label goes, the capsule pulls in to a circle, the circle
    /// shrinks to a dot.
    func dismiss(completion: @escaping () -> Void = {}) {
        guard isVisible, !isClosing, let layer = glass.layer, let content = hosting.layer else {
            if !isVisible { completion() }
            return
        }
        isClosing = true
        let shapes = Self.shapes(in: glass.bounds.size)
        let mask = CAShapeLayer()
        mask.frame = glass.bounds
        mask.path = shapes.dot
        layer.mask = mask

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            guard let self, self.isClosing else { return }
            self.orderOut(nil)
            self.isClosing = false
            self.glass.layer?.mask = nil
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.edge.path = shapes.full
            CATransaction.commit()
            completion()
        }
        let hide = CAKeyframeAnimation(keyPath: "path")
        hide.values = [shapes.full, shapes.circle, shapes.dot]
        hide.keyTimes = [0, 0.6, 1]
        hide.timingFunctions = [
            CAMediaTimingFunction(controlPoints: 0.6, 0, 0.8, 1),
            CAMediaTimingFunction(controlPoints: 0.6, 0, 0.8, 1),
        ]
        hide.duration = 0.15
        mask.add(hide, forKey: "reveal")
        // Without this, setting the path also starts Core Animation's own implicit fade
        // (0.25 s, its default curve), which runs over the explicit one and trails the glass.
        CATransaction.setDisableActions(true)
        edge.path = shapes.dot
        edge.add(hide, forKey: "reveal")

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        fade.duration = 0.04
        content.opacity = 0
        content.add(fade, forKey: "fade")
        CATransaction.commit()
    }

    /// The three stages as rounded rects with the same structure, so the path interpolates.
    private static func shapes(in size: CGSize) -> (dot: CGPath, circle: CGPath, full: CGPath) {
        func capsule(_ rect: CGRect) -> CGPath {
            let radius = min(rect.width, rect.height) / 2
            return CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        }
        return (
            capsule(CGRect(x: size.width / 2 - dotSize / 2, y: size.height / 2 - dotSize / 2, width: dotSize, height: dotSize)),
            capsule(CGRect(x: size.width / 2 - size.height / 2, y: 0, width: size.height, height: size.height)),
            capsule(CGRect(origin: .zero, size: size))
        )
    }
}

// MARK: - Agent cursor

/// The agent's own cursor, after Clicky's: a glowing blue triangle that is born beside the
/// pointer and flies in an arc to the window the agent is working in, so it is plain that
/// something other than you is acting there while you carry on. Hidden when no agent is
/// running: a cursor with nothing to show is decoration. Purely visual, it ignores the mouse
/// and never takes focus; the agent itself works through AppleScript and URLs.
///
/// Drawn inside one transparent full-screen panel and moved by a 60 fps timer, the way
/// Clicky does it. The first version moved a small window instead, and window moves are
/// not frame-synced: the flight stuttered visibly (2026-10-18).
@MainActor
final class AgentCursor {
    static let shared = AgentCursor()

    static var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "agentCursor") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "agentCursor") }
    }

    /// The app `life agente --passi` names for a step done through Cua Driver.
    static let cuaApp: String? = "cua"

    /// Where Clicky's buddy rests: down and to the right of the pointer's tip.
    private static let restOffset = CGPoint(x: 35, y: 25)

    private let panel: NSPanel
    private let model = AgentCursorModel()
    private var shownApp: String??
    private var timer: Timer?
    /// Following the pointer until there is a window to fly to.
    private var following = false
    private var flight: (from: CGPoint, control: CGPoint, to: CGPoint, start: CFTimeInterval)?
    private static let flightDuration: CFTimeInterval = 0.8

    private init() {
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.level = .screenSaver
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.contentView = NSHostingView(rootView: AgentCursorView(model: model))
    }

    func show(_ state: DictationController.AgentState?) {
        guard Self.isEnabled, let state else {
            fadeOut()
            return
        }
        switch state {
        case .working(Self.cuaApp, _):
            // Cua Driver draws its own cursor, at the exact spot it clicks: with this one too,
            // the triangle sat idle beside the pointer while the other worked (2026-10-22).
            fadeOut()
        case .working(let app, _):
            model.working = true
            if !panel.isVisible { appear() }
            guard shownApp != .some(app) else { return }
            shownApp = .some(app)
            // The step is reported as it starts, often before the app has a window up (a URL
            // still loading, Spotify still launching): look a moment later.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self, self.panel.isVisible, let app, let target = Self.windowPoint(of: app) else { return }
                self.fly(to: target)
            }
        case .done, .failed:
            model.working = false
        }
    }

    /// "Click here": flies to `point` and stays there, glowing, until the agent's line goes.
    /// Shown even with the cursor switched off, since here the cursor is the answer.
    func point(at point: NSPoint) {
        if !panel.isVisible { appear() }
        // The window under the pointer may be on another display than the one it was born on.
        if !panel.frame.contains(point), let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) {
            panel.setFrame(screen.frame, display: false)
        }
        shownApp = .some(nil)
        model.working = true
        // Land just below and right of the spot, like Clicky, so the tip does not hide it.
        fly(to: NSPoint(x: point.x + 8, y: point.y - 8))
    }

    // MARK: Coordinates

    /// AppKit screen point to the overlay's SwiftUI space (top-left origin).
    private func local(_ point: NSPoint) -> CGPoint {
        CGPoint(x: point.x - panel.frame.minX, y: panel.frame.maxY - point.y)
    }

    private func appear() {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main
        guard let screen else { return }
        panel.setFrame(screen.frame, display: false)
        let start = local(mouse)
        model.position = CGPoint(x: start.x + Self.restOffset.x, y: start.y + Self.restOffset.y)
        model.angle = -35
        model.scale = 1
        model.opacity = 0
        panel.alphaValue = 1
        panel.rejoinAllSpacesIfStranded()
        panel.orderFrontRegardless()
        withAnimation(.easeOut(duration: 0.25)) { model.opacity = 1 }
        following = true
        startTimer()
    }

    private func fly(to point: NSPoint) {
        guard panel.frame.contains(point) else {
            // ponytail: one overlay on the screen it was born on; a window on another display
            // gets no flight. A per-screen overlay is the fix if that shows up in practice.
            return
        }
        let from = model.position
        let to = local(point)
        // Clicky's arc: the control point sits above the midpoint, lifted by a share of the
        // distance, so the flight swoops instead of sliding.
        let distance = hypot(to.x - from.x, to.y - from.y)
        let control = CGPoint(x: (from.x + to.x) / 2, y: min(from.y, to.y) - max(60, distance * 0.3))
        following = false
        flight = (from, control, to, CACurrentMediaTime())
        startTimer()
    }

    private func startTimer() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        // Common modes, so the flight keeps going while a menu or a drag holds the run loop.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func tick() {
        if let flight {
            let raw = min(1, (CACurrentMediaTime() - flight.start) / Self.flightDuration)
            // Ease in and out, so it leaves and lands softly.
            let t = raw < 0.5 ? 2 * raw * raw : 1 - pow(-2 * raw + 2, 2) / 2
            let u = 1 - t
            let point = CGPoint(
                x: u * u * flight.from.x + 2 * u * t * flight.control.x + t * t * flight.to.x,
                y: u * u * flight.from.y + 2 * u * t * flight.control.y + t * t * flight.to.y
            )
            // Facing where it is going, nose first, like Clicky's; the triangle's tip points
            // up at 0 degrees, hence the quarter turn.
            let dx = point.x - model.position.x, dy = point.y - model.position.y
            if hypot(dx, dy) > 0.5 { model.angle = atan2(dy, dx) * 180 / .pi + 90 }
            model.scale = 1 + 0.3 * sin(.pi * t)
            model.position = point
            if raw >= 1 {
                self.flight = nil
                model.scale = 1
                withAnimation(.easeInOut(duration: 0.3)) { model.angle = -35 }
                stopTimer()
            }
        } else if following {
            let mouse = local(NSEvent.mouseLocation)
            let target = CGPoint(x: mouse.x + Self.restOffset.x, y: mouse.y + Self.restOffset.y)
            // A spring by hand: a fixed share of the gap per frame, smooth and a touch behind.
            model.position.x += (target.x - model.position.x) * 0.35
            model.position.y += (target.y - model.position.y) * 0.35
        } else {
            stopTimer()
        }
    }

    private func fadeOut() {
        shownApp = nil
        model.working = false
        following = false
        flight = nil
        stopTimer()
        guard panel.isVisible else { return }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.3
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated { self?.panel.orderOut(nil) }
        })
    }

    /// A point inside the front window of `app`, a third of the way down so it lands on the
    /// content rather than the toolbar. Window bounds and owner names need no Screen
    /// Recording permission, only titles do.
    private static func windowPoint(of app: String) -> NSPoint? {
        let name = app == "browser" ? defaultBrowserName() : app
        guard let name,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
              let window = windows.first(where: {
                  ($0[kCGWindowOwnerName as String] as? String) == name && ($0[kCGWindowLayer as String] as? Int) == 0
              }),
              let bounds = window[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: bounds),
              let primary = NSScreen.screens.first
        else { return nil }
        // CoreGraphics counts from the top of the primary screen, AppKit from its bottom.
        return NSPoint(x: rect.midX, y: primary.frame.maxY - (rect.minY + rect.height / 3))
    }

    private static func defaultBrowserName() -> String? {
        guard let probe = URL(string: "https://example.com"),
              let url = NSWorkspace.shared.urlForApplication(toOpen: probe) else { return nil }
        return Bundle(url: url)?.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? url.deletingPathExtension().lastPathComponent
    }
}

private final class AgentCursorModel: ObservableObject {
    @Published var working = false
    @Published var position = CGPoint.zero
    @Published var angle: Double = -35
    @Published var scale: CGFloat = 1
    @Published var opacity: Double = 0
}

/// The triangle, with a glow that breathes while the agent works and settles when it is done.
private struct AgentCursorView: View {
    @ObservedObject var model: AgentCursorModel

    private static let blue = Color(nsColor: .systemBlue)

    var body: some View {
        // TimelineView rather than a repeating animation: the position changes every frame,
        // and a repeatForever animation on the same view kept restarting with it.
        TimelineView(.animation(paused: !model.working)) { context in
            let breath = model.working
                ? (sin(context.date.timeIntervalSinceReferenceDate * 2 * .pi / 1.4) + 1) / 2
                : 0
            Triangle()
                .fill(Self.blue)
                .frame(width: 16, height: 16)
                .rotationEffect(.degrees(model.angle))
                .shadow(color: Self.blue, radius: 6 + 8 * breath)
                .scaleEffect(model.scale * (1 + 0.08 * breath))
                .position(model.position)
                .opacity(model.opacity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private struct Triangle: Shape {
        func path(in rect: CGRect) -> Path {
            var path = Path()
            path.move(to: CGPoint(x: rect.midX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
            path.closeSubpath()
            return path
        }
    }
}

extension NSWindow {
    /// Puts a window meant for every Space back on all of them when it has been left on one.
    ///
    /// macOS spreads a `canJoinAllSpaces` window over every Space when the flag is set, and does
    /// not look again. A display change can collapse it onto a single Space with the flag still
    /// on: on 2026-10-21 both of Detta's panels, up since 18/10, were on one of the LG's six
    /// Spaces and drawn nowhere on the other five, after the lid was closed on 19/10. Ordering
    /// front never moves a window to another Space; clearing the flag and setting it again
    /// makes macOS spread it afresh, in about 25 ms. The flush in between is what makes it work:
    /// without it only the final value goes out, equal to the old one, and nothing changes.
    @discardableResult
    func rejoinAllSpacesIfStranded() -> Bool {
        // Valid ordered out too: then it says whether ordering front would land on this Space.
        guard collectionBehavior.contains(.canJoinAllSpaces), !isOnActiveSpace else { return false }
        let behavior = collectionBehavior
        collectionBehavior = []
        CATransaction.flush()
        collectionBehavior = behavior
        return true
    }
}

/// A plain container that says when it has laid out its subviews.
private final class LayoutReportingView: NSView {
    var onLayout: () -> Void = {}

    override func layout() {
        super.layout()
        onLayout()
    }
}

/// Tells the panel when SwiftUI has actually laid out a new label. That happens a run loop
/// turn after the model changes, so a size read at the moment of the change is the old one.
private final class SizingHostingView<Content: View>: NSHostingView<Content> {
    var onResize: () -> Void = {}

    override func invalidateIntrinsicContentSize() {
        super.invalidateIntrinsicContentSize()
        onResize()
    }
}

// MARK: - Content

private final class IndicatorModel: ObservableObject {
    @Published var phase: DictationController.Phase = .idle
    @Published var level: Float = 0
    /// Which chord is running. Kept apart from the phase so the badge can name the mode
    /// without every phase having to carry it around.
    @Published var mode: PushToTalk.Mode = .dictate
    @Published var latched = false
    /// Parakeet's running transcript, which replaces "Listening" once there is one.
    @Published var live: String?
    /// Terms just added to the vocabulary. Non-empty means the badge shows those instead of
    /// the dictation phase.
    @Published var learned: [String] = []
    /// What the agent is doing, and whether the badge is showing it rather than dictation.
    @Published var agent: DictationController.AgentState?
    @Published var showsAgent = false
}

private struct IndicatorView: View {
    @ObservedObject var model: IndicatorModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 10) {
            glyph
            if isLive {
                liveLine
            } else {
                Text(label)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(isReply ? 3 : 1)
                    .truncationMode(.tail)
                    // A reply is a sentence, not a status word: as wide as its one line, up to
                    // 420 pt, then it wraps instead of growing the capsule past the window. A
                    // plain 420 left a short reply sitting in a half-empty capsule.
                    .frame(width: isReply ? replyWidth : nil, alignment: .leading)
            }
            if model.latched && model.phase == .recording && model.learned.isEmpty {
                Image(systemName: "lock.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
        }
        // No background and no border here: the glass is the window's own content view, and
        // anything drawn behind this would be a second layer stacked on it.
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .fixedSize()
    }

    /// The running transcript in a fixed 280 pt window (about the last seven words; growing with
    /// every word made the capsule twitch, and 420 felt like a banner).
    ///
    /// One view per word, slid left as the line grows: a head-truncated string re-cut the line
    /// on every word, so every letter changed place and the roll flickered like a departures
    /// board, and a content transition on the whole line ghosted it while it slid. Per word,
    /// only a new or re-heard word fades in and the rest just move.
    /// ponytail: only the last 30 words are laid out, far more than the window shows.
    private var liveLine: some View {
        let width: CGFloat = 280
        let words = label.split(separator: " ").map(String.init)
        let first = max(0, words.count - 30)
        let overflows = textWidth(words[first...].joined(separator: " ")) > width
        return HStack(spacing: textWidth(" ")) {
            // Keyed by position in the whole transcript plus the word, so a re-heard word is a
            // new view (it fades in) and the window moving on past 30 words changes no keys.
            ForEach(first..<words.count, id: \.self) { index in
                Text(words[index])
                    .id("\(index) \(words[index])")
                    .transition(reduceMotion ? .identity : AnyTransition(.blurReplace))
            }
        }
        .font(.system(size: 13, weight: .medium))
        .foregroundStyle(.primary)
        .fixedSize()
        .frame(width: width, alignment: overflows ? .trailing : .leading)
        .clipped()
        .mask {
            LinearGradient(stops: [.init(color: overflows ? .clear : .black, location: 0),
                                   .init(color: .black, location: 0.12)],
                           startPoint: .leading, endPoint: .trailing)
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: label)
    }

    private func textWidth(_ text: String) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13, weight: .medium)]).width
    }

    private var replyWidth: CGFloat {
        let line = (label as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13, weight: .medium)])
        return min(ceil(line.width) + 1, 420)
    }

    private var isLive: Bool {
        model.phase == .recording && model.learned.isEmpty && !model.showsAgent && !(model.live ?? "").isEmpty
    }

    /// A finished agent's sentence, which wraps, rather than a one-word status.
    private var isReply: Bool {
        guard model.learned.isEmpty, model.showsAgent, let agent = model.agent else { return false }
        if case .working = agent { return false }
        return true
    }

    @ViewBuilder
    private var glyph: some View {
        if !model.learned.isEmpty {
            Image(systemName: "text.book.closed.fill")
        } else if model.showsAgent, let agent = model.agent {
            switch agent {
            case .working: ProgressView().controlSize(.small).scaleEffect(0.8)
            case .done: Image(systemName: "checkmark.circle.fill")
            case .failed: Image(systemName: "exclamationmark.triangle.fill")
            }
        } else {
            phaseGlyph
        }
    }

    @ViewBuilder
    private var phaseGlyph: some View {
        switch model.phase {
        case .recording:
            if model.mode == .command {
                Image(systemName: "wand.and.sparkles")
            } else if model.mode == .agent {
                Image(systemName: "bolt.fill")
            }
            LevelMeter(level: model.level)
        case .thinking:
            ProgressView().controlSize(.small).scaleEffect(0.8)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
        case .idle:
            Image(systemName: "mic")
        }
    }

    private var label: String {
        if let first = model.learned.first {
            let others = model.learned.count - 1
            return others > 0 ? "Learned “\(first)” and \(others) more" : "Learned “\(first)”"
        }
        if model.showsAgent, let agent = model.agent {
            switch agent {
            case .working(_, let label): return label
            case .done(let text), .failed(let text): return text
            }
        }
        switch model.phase {
        case .recording:
            if isLive, let live = model.live { return live }
            switch model.mode {
            case .dictate: return "Listening"
            case .raw: return "Listening, verbatim"
            case .command: return "Scribe"
            case .agent: return "Agent"
            }
        case .thinking:
            switch model.mode {
            case .command: return "Writing…"
            case .agent: return "Working…"
            default: return "Transcribing…"
            }
        case .failed(let message): return message
        case .idle: return "Ready"
        }
    }
}

/// Five bars driven by the live input level. Fixed per-bar weights instead of a timer:
/// the meter already moves with the voice, and an idle animation would just burn CPU.
private struct LevelMeter: View {
    let level: Float

    private static let weights: [Float] = [0.45, 0.8, 1.0, 0.7, 0.35]

    var body: some View {
        HStack(alignment: .center, spacing: 3) {
            ForEach(Array(Self.weights.enumerated()), id: \.offset) { _, weight in
                Capsule()
                    .fill(Color.accentColor)
                    .frame(width: 3, height: height(weight))
            }
        }
        .frame(height: 18)
        .animation(.spring(response: 0.18, dampingFraction: 0.6), value: level)
    }

    private func height(_ weight: Float) -> CGFloat {
        let amplified = min(1, level * 2.2)
        return CGFloat(3 + amplified * weight * 15)
    }
}
