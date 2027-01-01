import AppKit
import ScreenCaptureKit
@testable import ShotputKit

// Scrolling captures against the real screen, which the offline checks can't
// reach. Another process shows the page, since Shotput leaves its own windows out. Needs Screen
// Recording for the terminal.

private let pageSize = CGSize(width: 560, height: 480)
private nonisolated(unsafe) var failures = 0

private func expect(_ passed: Bool, _ label: String) {
    print("  \(passed ? "ok" : "FAIL")  \(label)")
    if !passed { failures += 1 }
}

private let documentHeight: CGFloat = 2_400

private final class PageView: NSView {
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.setFill()
        dirtyRect.fill()
        for row in 0 ..< Int(documentHeight / 40) {
            let y = CGFloat(row) * 40
            guard CGRect(x: 0, y: y, width: bounds.width, height: 40).intersects(dirtyRect) else { continue }
            if row % 2 == 0 {
                NSColor(white: 0.95, alpha: 1).setFill()
                CGRect(x: 0, y: y, width: bounds.width, height: 40).fill()
            }
            NSColor(hue: CGFloat(row * 37 % 100) / 100, saturation: 0.7, brightness: 0.8, alpha: 1).setFill()
            CGRect(x: 16, y: y + 10, width: 20, height: 20).fill()
            ("Row \(row): the quick brown fox number \(row * 7919 % 1000)" as NSString)
                .draw(at: CGPoint(x: 52, y: y + 11), withAttributes: [.font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.black])
        }
    }
}

/// The page, scrolled from top to bottom and then left still.
@MainActor
func livePage(at origin: String) {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let parts = origin.split(separator: ",").compactMap { Double($0) }
    let panel = NSPanel(
        contentRect: CGRect(x: parts[0], y: parts[1], width: pageSize.width, height: pageSize.height),
        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
    )
    panel.level = .floating
    let scroll = NSScrollView(frame: CGRect(origin: .zero, size: pageSize))
    scroll.documentView = PageView(frame: CGRect(x: 0, y: 0, width: pageSize.width, height: documentHeight))
    panel.contentView = scroll
    panel.orderFrontRegardless()
    let began = Date()
    let timer = Timer(timeInterval: 1 / 60, repeats: true) { _ in
        // A moment still, then a smooth scroll, in whole pixels as AppKit does.
        let time = max(0, Date().timeIntervalSince(began) - 1.5)
        let eased = min(time / 3.5, 1)
        let y = (eased * eased * (3 - 2 * eased) * (documentHeight - pageSize.height) * 2).rounded() / 2
        scroll.contentView.scroll(to: CGPoint(x: 0, y: y))
        scroll.reflectScrolledClipView(scroll.contentView)
        if Date().timeIntervalSince(began) > 9 { exit(0) }
    }
    RunLoop.main.add(timer, forMode: .common)
    app.run()
}

@MainActor
func liveHarness(to path: String) {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    guard CGPreflightScreenCaptureAccess() else {
        print("skipped: this terminal doesn't have Screen Recording")
        exit(3)
    }
    let screen = NSScreen.main!
    let rect = CGRect(x: screen.visibleFrame.minX + 60, y: screen.visibleFrame.minY + 120, width: pageSize.width, height: pageSize.height)
    let page = Process()
    page.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    page.arguments = ["live-page", "\(rect.minX),\(rect.minY)"]
    try! page.run()

    Task {
        try await Task.sleep(for: .milliseconds(700))
        let region = CaptureRegion(rect: rect, screen: screen)
        var delivered: Capture?
        ScrollCapture.shared.deliver = { delivered = $0 }
        ScrollCapture.shared.begin(region, appName: nil)

        try await Task.sleep(for: .seconds(5))
        ScrollCapture.shared.finish()
        // What any other capture shortcut does next. The image has to arrive all the same.
        ScrollCapture.shared.cancel()
        try await Task.sleep(for: .milliseconds(500))

        let scale = screen.backingScaleFactor
        if let image = delivered?.image {
            expect(image.width == Int(pageSize.width * scale), "scrolling capture is \(image.width) px wide")
            expect(image.height == Int(documentHeight * scale), "and the whole page tall, \(image.height) of \(Int(documentHeight * scale))")
            write(image, scale: scale, to: path)
        } else {
            expect(false, "scrolling capture delivers an image")
        }
        expect(!ScrollCapture.shared.isActive, "and lets go")

        page.terminate()
        print(failures == 0 ? "all checks passed" : "\(failures) check(s) failed")
        exit(failures == 0 ? 0 : 1)
    }
    app.run()
}
