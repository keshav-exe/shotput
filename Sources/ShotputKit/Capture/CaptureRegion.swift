import AppKit

/// Part of the live screen: where a scrolling capture or a timed capture looks.
struct CaptureRegion {
    /// Global Cocoa coordinates.
    var rect: CGRect
    var screen: NSScreen
    /// The window that was picked, when one was.
    var window: WindowInfo?

    /// The region as ScreenCaptureKit wants it: from the display's top-left corner, in points.
    var displayRect: CGRect {
        CGRect(x: rect.minX - screen.frame.minX, y: screen.frame.maxY - rect.maxY, width: rect.width, height: rect.height)
    }
}

extension CaptureRegion {
    /// Nil when the selection ended without picking a place.
    @MainActor
    init?(_ outcome: SelectionOverlay.Outcome) {
        switch outcome {
        case .cancelled, .color: return nil
        case let .area(rect, shot):
            let origin = shot.screen.frame.origin
            self.init(rect: rect.offsetBy(dx: origin.x, dy: origin.y), screen: shot.screen)
        case let .window(info, shot):
            self.init(rect: info.frame, screen: shot.screen, window: info)
        case let .screen(shot):
            self.init(rect: shot.screen.frame, screen: shot.screen)
        }
    }
}

extension CaptureCoordinator.Purpose {
    /// What a click does, beside the pointer.
    var clickHint: String {
        switch self {
        case .image, .annotate: L("Click to capture")
        case .text: L("Click to copy text")
        case .scroll: L("Click to start scrolling")
        case .timer: L("Click to start the timer")
        }
    }
}
