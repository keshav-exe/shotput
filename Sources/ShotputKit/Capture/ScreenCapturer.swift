import AppKit
import ScreenCaptureKit

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }

    static var underMouse: NSScreen? {
        let mouse = NSEvent.mouseLocation
        return screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? main
    }
}

/// A still of one display.
struct DisplayShot {
    let screen: NSScreen
    let image: CGImage
    /// Pixels per point.
    let scale: CGFloat

    /// Crops a rect given in the screen's own bottom-left point coordinates.
    func crop(_ rect: CGRect) -> CGImage? {
        image.cropping(to: CGRect(
            x: rect.minX * scale,
            y: (screen.frame.height - rect.maxY) * scale,
            width: rect.width * scale,
            height: rect.height * scale
        ).integral)
    }
}

/// An on-screen window, in global Cocoa coordinates. Ordered front to back.
struct WindowInfo {
    let id: CGWindowID
    let frame: CGRect
    var ownerName: String? = nil
}

@MainActor
enum ScreenCapturer {
    /// Display stills need the same displays and Shotput's app. Window captures and stills that
    /// include Shotput's windows need a fresh window list.
    private static var cached: SCShareableContent?
    private static var refreshing: Task<SCShareableContent, Error>?
    private static var displayGeneration = 0
    private static var screensObserver: Any?
    private static var wakeObserver: Any?

    static func shareableContent() async throws -> SCShareableContent {
        observeScreensIfNeeded()
        let generation = displayGeneration
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        try Task.checkCancellation()
        if generation == displayGeneration { cached = content }
        return content
    }

    private static var matchingContent: SCShareableContent? {
        guard let cached,
              Set(cached.displays.map(\.displayID)) == Set(NSScreen.screens.compactMap(\.displayID)) else { return nil }
        // ScreenCaptureKit may leave Shotput out of the list when it has no windows yet.
        if NSApp?.windows.contains(where: \.isVisible) == true,
           !cached.applications.contains(where: { $0.processID == ProcessInfo.processInfo.processIdentifier }) { return nil }
        return cached
    }

    static func displayContent() async throws -> SCShareableContent {
        if let matchingContent { return matchingContent }
        return try await refreshDisplayContent().value
    }

    /// Stills of the displays, from cached content when it serves. If ScreenCaptureKit turns the
    /// cached content down (a display slept, or changed), it asks again once before giving up,
    /// so a stale cache never reads as missing permission.
    static func stills(only: NSScreen? = nil, showsCursor: Bool = false) async throws -> [DisplayShot] {
        // Picking out single windows, Shotput's own or the desktop icons, needs the list as it is now.
        if Settings.shared.capturesOwnWindows || Settings.shared.hidesDesktopIcons {
            return try await captureDisplays(try await shareableContent(), only: only, showsCursor: showsCursor)
        }
        do {
            return try await captureDisplays(try await displayContent(), only: only, showsCursor: showsCursor)
        } catch {
            invalidateDisplayContent()
            return try await captureDisplays(try await shareableContent(), only: only, showsCursor: showsCursor)
        }
    }

    /// Fills an empty cache off the capture path.
    static func warmUp() {
        guard matchingContent == nil, refreshing == nil, CGPreflightScreenCaptureAccess() else { return }
        _ = refreshDisplayContent()
    }

    private static func refreshDisplayContent() -> Task<SCShareableContent, Error> {
        if let refreshing { return refreshing }
        let generation = displayGeneration
        let task = Task {
            defer { if generation == displayGeneration { refreshing = nil } }
            return try await shareableContent()
        }
        refreshing = task
        return task
    }

    private static func invalidateDisplayContent() {
        displayGeneration += 1
        cached = nil
        refreshing?.cancel()
        refreshing = nil
    }

    private static func observeScreensIfNeeded() {
        guard screensObserver == nil else { return }
        screensObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                invalidateDisplayContent()
                warmUp()
            }
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                invalidateDisplayContent()
                warmUp()
            }
        }
    }

    /// Stills of every display, or of one, taken at the same time. Shotput's own windows are left
    /// out, unless Settings asks for its normal windows; its previews, HUDs, and shelves are
    /// always left out.
    static func captureDisplays(_ content: SCShareableContent, only: NSScreen? = nil, showsCursor: Bool = false) async throws -> [DisplayShot] {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let own = content.applications.filter { $0.processID == ownPID }
        let includesOwn = Settings.shared.capturesOwnWindows
        let ownFloating = includesOwn
            ? content.windows.filter { $0.owningApplication?.processID == ownPID && $0.windowLayer != 0 }
            : []
        // Finder draws the icons in one window per display, just above the wallpaper.
        let iconLevel = Int(CGWindowLevelForKey(.desktopIconWindow))
        let icons = Settings.shared.hidesDesktopIcons ? content.windows.filter { $0.windowLayer == iconLevel } : []
        let ownWindows = icons.isEmpty ? [] : content.windows.filter { $0.owningApplication?.processID == ownPID }
        var jobs: [(screen: NSScreen, filter: SCContentFilter, configuration: SCStreamConfiguration)] = []
        for display in content.displays {
            guard let screen = NSScreen.screens.first(where: { $0.displayID == display.displayID }),
                  only == nil || only == screen else { continue }
            let filter = includesOwn
                ? SCContentFilter(display: display, excludingWindows: ownFloating + icons)
                : !icons.isEmpty ? SCContentFilter(display: display, excludingWindows: ownWindows + icons)
                : SCContentFilter(display: display, excludingApplications: own, exceptingWindows: [])
            let scale = CGFloat(filter.pointPixelScale)
            let configuration = SCStreamConfiguration()
            configuration.width = Int(CGFloat(display.width) * scale)
            configuration.height = Int(CGFloat(display.height) * scale)
            configuration.showsCursor = showsCursor
            configuration.captureResolution = .best
            configuration.colorSpaceName = CGColorSpace.sRGB
            jobs.append((screen, filter, configuration))
        }
        // Every display at once: with two or three screens, waiting on each in turn was most of
        // the delay between the shortcut and the selection.
        let images = try await withThrowingTaskGroup(of: (Int, CGImage).self) { group in
            for (index, job) in jobs.enumerated() {
                let filter = job.filter, configuration = job.configuration
                group.addTask {
                    (index, try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration))
                }
            }
            var images: [Int: CGImage] = [:]
            for try await (index, image) in group { images[index] = image }
            return images
        }
        return jobs.enumerated().compactMap { index, job in
            guard let image = images[index] else { return nil }
            return DisplayShot(screen: job.screen, image: image, scale: CGFloat(image.width) / job.screen.frame.width)
        }
    }

    /// One window on its own, with transparent corners and nothing overlapping it.
    static func captureWindow(
        _ id: CGWindowID, in content: SCShareableContent, includesShadow: Bool = false
    ) async throws -> (image: CGImage, scale: CGFloat)? {
        guard let window = content.windows.first(where: { $0.windowID == id }) else { return nil }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let scale = CGFloat(filter.pointPixelScale)
        let configuration = SCStreamConfiguration()
        configuration.width = Int(filter.contentRect.width * scale)
        configuration.height = Int(filter.contentRect.height * scale)
        configuration.showsCursor = false
        configuration.captureResolution = .best
        configuration.ignoreShadowsSingleWindow = !includesShadow
        configuration.colorSpaceName = CGColorSpace.sRGB
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        return (image, scale)
    }

    /// Normal app windows, front to back. Used for snapping and for window capture.
    static func onScreenWindows() -> [WindowInfo] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return [] }
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let includesOwn = Settings.shared.capturesOwnWindows

        return list.compactMap { info in
            guard info[kCGWindowLayer as String] as? Int == 0,
                  includesOwn || info[kCGWindowOwnerPID as String] as? pid_t != ownPID,
                  info[kCGWindowAlpha as String] as? Double ?? 1 > 0,
                  let id = info[kCGWindowNumber as String] as? CGWindowID,
                  let boundsDictionary = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDictionary),
                  bounds.width >= 40, bounds.height >= 40 else { return nil }
            // Core Graphics measures from the top of the primary display, Cocoa from its bottom.
            return WindowInfo(id: id, frame: CGRect(
                x: bounds.minX, y: primaryHeight - bounds.maxY, width: bounds.width, height: bounds.height
            ), ownerName: info[kCGWindowOwnerName as String] as? String)
        }
    }
}
