import AppKit
import ScreenCaptureKit

/// A picture of the display under the pointer, taken when the agent chord goes down, the way
/// HeyClicky does it: what is on screen is what "this site" or "where do I click" refers to.
/// Needs Screen Recording; without it the agent still runs, on text context alone.
enum ScreenShot {
    struct Shot {
        let url: URL
        let width: Int
        let height: Int
        /// The display's frame in AppKit coordinates, to map a point in the picture back.
        let frame: CGRect
    }

    /// Long side the models read best at; a full Retina frame is only more tokens.
    private static let maxSide = 1280

    @MainActor
    static func capture() async -> Shot? {
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main,
              let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        else { return nil }
        let frame = screen.frame
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first(where: { $0.displayID == number.uint32Value }) else { return nil }
            // Detta's own badge and cursor are not part of what the user is looking at.
            let mine = content.applications.filter { $0.bundleIdentifier == Bundle.main.bundleIdentifier }
            let filter = SCContentFilter(display: display, excludingApplications: mine, exceptingWindows: [])
            let config = SCStreamConfiguration()
            let scale = Double(maxSide) / max(frame.width, frame.height)
            config.width = Int(frame.width * scale)
            config.height = Int(frame.height * scale)
            config.showsCursor = false
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            guard let jpeg = NSBitmapImageRep(cgImage: image)
                .representation(using: .jpeg, properties: [.compressionFactor: 0.7]) else { return nil }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("detta-schermo.jpg")
            try jpeg.write(to: url)
            return Shot(url: url, width: image.width, height: image.height, frame: frame)
        } catch {
            RunLog.append(["event": "screenshot failed", "error": error.localizedDescription,
                           "at": ISO8601DateFormatter().string(from: Date())])
            return nil
        }
    }

    /// A point given as fractions of the picture, back on the screen in AppKit coordinates.
    static func screenPoint(_ fx: Double, _ fy: Double, in frame: CGRect) -> NSPoint {
        NSPoint(x: frame.minX + fx * frame.width, y: frame.maxY - fy * frame.height)
    }
}
