// Shows the notch drop island on screen in each of its states and captures the top of the screen,
// so the glass and its gradient render as they really do. That needs Screen Recording for the
// terminal that runs it; without it, each state is drawn offscreen instead.
import AppKit
import SwiftUI
import UniformTypeIdentifiers
@testable import ShotputKit

@MainActor
func notchHarness(to path: String) {
    let base = (path as NSString).deletingPathExtension
    guard let screen = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }) ?? NSScreen.screens.first,
          var geometry = NotchGeometry(screen) else { fatalError("No screen") }
    // SHOTPUT_FLOATING=1 draws the Dynamic Island a screen without a notch gets, away from the
    // camera so it can be seen on a notched one too.
    if ProcessInfo.processInfo.environment["SHOTPUT_FLOATING"] == "1" {
        let bar = max(screen.frame.maxY - screen.visibleFrame.maxY, 24)
        geometry = NotchGeometry(
            screenFrame: screen.frame, size: CGSize(width: NotchGeometry.pillGap, height: min(bar, 40) - 4),
            midX: screen.frame.minX + screen.frame.width * 0.3, isHardware: false, topInset: 2
        )
    }

    // Run from the package, the harness has no bundle icon; the ears should show Shotput's.
    if let icon = NSImage(contentsOfFile: "Resources/AppIcon.icns") { AppMark.image = icon }
    let model = NotchDropModel()
    model.geometry = geometry
    model.total = 4
    let window = NotchWindow()
    window.contentView = NotchDropHostingView(model: model)
    window.setFrame(geometry.windowFrame, display: true)
    // A page of text and colour behind the island, so the glass has something to bend, and the
    // captures show that and not whatever is open.
    let page = NSWindow(contentRect: geometry.windowFrame, styleMask: .borderless, backing: .buffered, defer: false)
    page.level = NSWindow.Level(rawValue: window.level.rawValue - 1)
    page.isReleasedWhenClosed = false
    page.contentView = NSHostingView(rootView: HarnessPage())
    page.setFrame(geometry.windowFrame, display: true)
    page.orderFrontRegardless()
    window.orderFrontRegardless()
    defer { page.orderOut(nil) }

    // A mix of kinds in the tray, so its filters show. Unpinned again at the end.
    let before = Set(PinStore.shared.pins.map(\.id))
    let samples = FileManager.default.temporaryDirectory.appendingPathComponent("shotput-tray-samples", isDirectory: true)
    try? FileManager.default.createDirectory(at: samples, withIntermediateDirectories: true)
    var sampleFiles: [URL] = []
    for (name, data) in [("Release notes.txt", Data("Shotput".utf8)), ("Brief.pdf", pdfData()), ("Assets.zip", Data([0x50, 0x4B, 0x05, 0x06] + Array(repeating: 0, count: 18)))] {
        let url = samples.appendingPathComponent(name)
        try? data.write(to: url)
        sampleFiles.append(url)
    }
    sampleFiles.append(URL(fileURLWithPath: "docs/editor.png"))
    let pinned = Task { await PinStore.shared.pin(files: sampleFiles) }
    while !pinned.isCancelled, PinStore.shared.pins.count < before.count + sampleFiles.count {
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        if PinStore.shared.pins.count >= before.count + sampleFiles.count { break }
    }
    if let source = NSImage(contentsOfFile: "docs/editor.png")?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
        PinStore.shared.pin(Capture(image: source, scale: 2))
    }
    defer {
        PinStore.shared.remove(PinStore.shared.pins.filter { !before.contains($0.id) })
        try? FileManager.default.removeItem(at: samples)
    }
    model.total = PinStore.shared.pins.count

    // Reordering keeps everything else in place and sticks.
    let order = PinStore.shared.pins.map(\.id)
    if order.count >= 3 {
        PinStore.shared.move([order[order.count - 1]], before: order[0])
        print(PinStore.shared.pins.map(\.id) == [order[order.count - 1]] + order.dropLast() ? "  ok    a pin moves to the front" : "  FAIL  a pin moves to the front")
        PinStore.shared.move([order[order.count - 1]], before: nil)
        print(PinStore.shared.pins.map(\.id) == order ? "  ok    and back to the end" : "  FAIL  and back to the end")
        PinStore.shared.move([order[0], order[1]], before: order[order.count - 1])
        let expected = Array(order.dropFirst(2).dropLast()) + [order[0], order[1], order[order.count - 1]]
        print(PinStore.shared.pins.map(\.id) == expected ? "  ok    several move together, in their order" : "  FAIL  several move together, in their order")
    }

    let isFloating = geometry.isFloating
    if !isFloating { checkTray() }

    let files = ["pdf", "key", "zip"].map { NSWorkspace.shared.icon(for: UTType(filenameExtension: $0) ?? .data) }
    let states: [(String, NotchDropModel.Phase, DragPayload)] = [
        ("armed", .armed, DragPayload(count: 3, icons: files)),
        ("near", .near, DragPayload(count: 1, name: "Quarterly review final v2.pdf", icons: [files[0]])),
        ("targeted", .targeted, DragPayload(count: 3, icons: files)),
        ("pinned", .pinned(3), DragPayload(count: 3, icons: files)),
        ("already", .alreadyPinned, DragPayload(count: 1, icons: files)),
        ("badge", .badge, DragPayload()),
        ("tray", .tray, DragPayload()),
        ("tray-hover", .tray, DragPayload()),
        ("tray-picking", .tray, DragPayload()),
        ("side-bubble", .hidden, DragPayload()),
    ]
    let frame = geometry.windowFrame
    let top = (NSScreen.screens.first?.frame.maxY ?? frame.maxY) - frame.maxY
    for (name, phase, payload) in states {
        model.payload = payload
        model.showsSideBubble = name == "side-bubble"
        if phase == .tray { model.trayView = PinTray.shared.notchContent(model.trayChrome) {} }
        model.phase = phase
        // The tray goes into the window on the next turn; only then can it scroll.
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        if name == "tray-hover", let cell = PinTray.shared.cellsForTesting.first(where: \.pin.isImage) {
            let layout = PreviewDockLayout(size: PinCell.picture, count: 4, isCompact: true)
            cell.hoverForTesting(at: CGPoint(x: layout.dock.minX + layout.center(of: 3), y: layout.dock.midY))
        }
        if name == "tray-picking" { PinTray.shared.startPickingForTesting(2) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.9))
        let file = "\(base)-\(name).png"
        if !captureScreen(frame, top: top, to: file), let host = window.contentView,
           let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            // Without Screen Recording the island is drawn offscreen: layout and text are
            // right, but Liquid Glass draws as nothing.
            host.cacheDisplay(in: host.bounds, to: rep)
            if let image = rep.cgImage { try? ImageCoding.pngData(image, scale: 2)?.write(to: URL(fileURLWithPath: file)) }
        }
        print("wrote \(file)")
    }
    guard !isFloating else { return window.orderOut(nil) }
    // The island opening and closing, as a film, and a pin leaving the open tray.
    model.showsSideBubble = false
    model.phase = .badge
    RunLoop.main.run(until: Date().addingTimeInterval(0.6))
    let film = Process()
    try? FileManager.default.removeItem(atPath: "\(base)-open.mov")
    film.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    film.arguments = ["-x", "-v", "-V", "5", "-R", "\(Int(frame.minX)),\(Int(top)),\(Int(frame.width)),\(Int(frame.height))", "\(base)-open.mov"]
    try? film.run()
    RunLoop.main.run(until: Date().addingTimeInterval(2))
    model.trayView = PinTray.shared.notchContent(model.trayChrome) {}
    model.phase = .tray
    RunLoop.main.run(until: Date().addingTimeInterval(1.2))
    if let first = PinStore.shared.pins.first { PinStore.shared.remove(first) }
    PinTray.shared.sync(animated: true)
    RunLoop.main.run(until: Date().addingTimeInterval(1))
    model.phase = .badge
    while film.isRunning { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
    if before.isEmpty {
        PinStore.shared.removeAll()
        model.trayView = PinTray.shared.notchContent(model.trayChrome) {}
        model.phase = .tray
        RunLoop.main.run(until: Date().addingTimeInterval(0.9))
        _ = captureScreen(frame, top: top, to: "\(base)-empty.png")
    }
    window.orderOut(nil)
}

/// The real controller: what opens the tray, what keeps it, and what closes it.
@MainActor
private func checkTray() {
    func expect(_ condition: Bool, _ label: String) { print("  \(condition ? "ok   " : "FAIL ") \(label)") }
    func run(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
    let drop = NotchDrop.shared
    guard let island = NotchGeometry.resting()?.hangingRect(CGSize(width: 560, height: 300)),
          !island.contains(NSEvent.mouseLocation) else { return print("  skip  the pointer is at the notch") }

    drop.openTray(focused: false)
    expect(drop.model.phase == .tray, "a peek opens the tray")
    run(1.3)
    expect(drop.model.isResting, "and it closes with the pointer elsewhere")

    drop.openTray(focused: true)
    run(1.3)
    expect(drop.model.phase == .tray, "a clicked tray stays")
    let cells = PinTray.shared.cellsForTesting
    expect(cells.count == PinStore.shared.pins.count, "every pin is in the strip")
    if let last = PinStore.shared.pins.last {
        PinStore.shared.move([last.id], before: PinStore.shared.pins.first?.id)
        PinTray.shared.sync(animated: true)
        let moved = PinTray.shared.cellsForTesting
        expect(moved.first === cells.last && moved.count == cells.count, "reordering moves the same cells")
        PinStore.shared.move([last.id], before: nil)
        PinTray.shared.sync(animated: false)
    }
    drop.closeTray()
    run(0.6)
    expect(drop.model.isResting && drop.model.trayView == nil, "closing lets the tray go")

    drop.announcePinned(1, icons: [])
    run(0.3)
    expect(drop.model.phase == .pinned(1), "a pin is announced")
    drop.openTray(focused: true)
    run(1.8)
    expect(drop.model.phase == .tray, "opening the announcement keeps the tray open past it")
    drop.closeTray()
    run(0.6)
    drop.announcePinned(1, icons: [])
    run(2.2)
    expect(drop.model.isResting, "left alone, the announcement goes")
}

struct HarnessPage: View {
    var body: some View {
        ZStack(alignment: .topLeading) {
            Color(white: 0.97)
            VStack(alignment: .leading, spacing: 9) {
                ForEach(0 ..< 24, id: \.self) { line in
                    Text("The quick brown fox jumps over the lazy dog, line \(line), and then some more words to fill it.")
                        .font(.system(size: 13, weight: line % 4 == 0 ? .bold : .regular))
                        .foregroundStyle([Color.black, .blue, .black, .red][line % 4])
                        .lineLimit(1)
                }
            }
            .padding(12)
        }
    }
}

private func captureScreen(_ frame: CGRect, top: CGFloat, to file: String) -> Bool {
    let capture = Process()
    capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    capture.arguments = ["-x", "-R", "\(Int(frame.minX)),\(Int(top)),\(Int(frame.width)),\(Int(frame.height) - 30)", file]
    capture.standardError = FileHandle.nullDevice
    try? capture.run()
    capture.waitUntilExit()
    return capture.terminationStatus == 0
}

/// A one-page PDF, for a document pin.
private func pdfData() -> Data {
    let data = NSMutableData()
    var box = CGRect(x: 0, y: 0, width: 200, height: 260)
    guard let consumer = CGDataConsumer(data: data), let pdf = CGContext(consumer: consumer, mediaBox: &box, nil) else { return Data() }
    pdf.beginPDFPage(nil)
    pdf.setFillColor(CGColor(gray: 0.2, alpha: 1))
    pdf.fill(CGRect(x: 20, y: 200, width: 160, height: 12))
    pdf.endPDFPage()
    pdf.closePDF()
    return data as Data
}
