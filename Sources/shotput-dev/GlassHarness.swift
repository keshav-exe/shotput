// The bars and notes that float over other apps, on a white page of text: their glass has to stay
// readable there, and it only draws on screen.
import AppKit
import SwiftUI
@testable import ShotputKit

@MainActor
func glassHarness(to path: String) {
    NSApplication.shared.setActivationPolicy(.accessory)
    let size = CGSize(width: 760, height: 420)
    let root = ZStack {
        HarnessPage()
        VStack(spacing: 8) {
            CaptureBarView(defaultMode: .area) { _ in }
            HUDView(message: "Copied pinned screenshot", icon: .check)
            HistoryStripView(model: HistoryPanelModel(), panel: HistoryPanel.shared).frame(height: 180)
        }
    }
    let panel = NSPanel(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    panel.level = .floating
    panel.contentView = NSHostingView(rootView: root.frame(width: size.width, height: size.height))
    panel.center()
    panel.orderFrontRegardless()
    RunLoop.main.run(until: Date().addingTimeInterval(1))
    let capture = Process()
    capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    capture.arguments = ["-x", "-o", "-l", "\(panel.windowNumber)", path]
    try? capture.run()
    while capture.isRunning { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    print(capture.terminationStatus == 0 ? "wrote \(path)" : "couldn't capture the window")
}
