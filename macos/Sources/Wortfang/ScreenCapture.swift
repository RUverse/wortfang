import AppKit
import ImageIO
import ScreenCaptureKit

/// A frozen picture of one display.
struct Capture {
    var image: CGImage
    var displayID: CGDirectDisplayID
    /// The display's frame in AppKit screen coordinates (points, origin bottom left).
    var frame: CGRect
    var sourceTitle: String
}

enum CaptureError: LocalizedError {
    case permission
    case noDisplay

    var errorDescription: String? {
        switch self {
        case .permission:
            return "Wortfang needs permission to see your screen. Open System Settings → Privacy & Security → Screen & System Audio Recording, "
                + "turn Wortfang on, then quit and reopen Wortfang."
        case .noDisplay:
            return "Couldn't find the display to read."
        }
    }
}

enum ScreenCapture {
    static var hasPermission: Bool { CGPreflightScreenCaptureAccess() }

    static func openPermissionSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }

    /// Grabs the display the active window (the game) is on.
    static func grab() async throws -> Capture {
        guard hasPermission else {
            CGRequestScreenCaptureAccess() // asks once; later the person has to go to System Settings
            throw CaptureError.permission
        }
        let (displayID, title) = frontmostWindow()
        return try await shoot(displayID: displayID, title: title, excluding: [])
    }

    /// Photographs the same display again, for a screen that has moved on. The overlay's own window is left out
    /// of the picture, so it can stay where it is.
    static func regrab(_ old: Capture, excludingWindow windowNumber: Int) async throws -> Capture {
        try await shoot(displayID: old.displayID, title: old.sourceTitle, excluding: [CGWindowID(windowNumber)])
    }

    private static func shoot(displayID: CGDirectDisplayID, title: String, excluding: [CGWindowID]) async throws -> Capture {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first,
              let screen = NSScreen.screens.first(where: { $0.displayID == display.displayID }) else { throw CaptureError.noDisplay }
        let skip = content.windows.filter { excluding.contains($0.windowID) }
        let filter = SCContentFilter(display: display, excludingWindows: skip)
        let config = SCStreamConfiguration()
        let scale = CGFloat(filter.pointPixelScale)
        config.width = Int(filter.contentRect.width * scale)
        config.height = Int(filter.contentRect.height * scale)
        config.showsCursor = false
        config.captureResolution = .best
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        return Capture(image: image, displayID: display.displayID, frame: screen.frame, sourceTitle: title)
    }

    /// The display under the frontmost app's main window, and that window's title. Falls back to the display under the pointer.
    private static func frontmostWindow() -> (CGDirectDisplayID, String) {
        let app = NSWorkspace.shared.frontmostApplication
        var point = CGEvent(source: nil)?.location ?? .zero
        var title = ""
        if let app, app.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            title = app.localizedName ?? ""
            let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
            if let window = windows.first(where: { ($0[kCGWindowOwnerPID as String] as? pid_t) == app.processIdentifier
                    && ($0[kCGWindowLayer as String] as? Int) == 0 }),
               let boundsDict = window[kCGWindowBounds as String] as? NSDictionary,
               let bounds = CGRect(dictionaryRepresentation: boundsDict) {
                point = CGPoint(x: bounds.midX, y: bounds.midY)
                if let name = window[kCGWindowName as String] as? String, !name.isEmpty { title = name }
            }
        }
        var id: CGDirectDisplayID = CGMainDisplayID()
        var count: UInt32 = 0
        CGGetDisplaysWithPoint(point, 1, &id, &count)
        let trimmed = title.trimmingCharacters(in: .whitespaces)
        return (count > 0 ? id : CGMainDisplayID(), String(trimmed.prefix(60)))
    }

    static func loadFile(_ path: String) throws -> CGImage {
        let url = URL(fileURLWithPath: path) as CFURL
        guard let source = CGImageSourceCreateWithURL(url, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return image
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }
}
