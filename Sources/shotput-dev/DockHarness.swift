// The preview's controls at the largest and smallest card sizes, in each state: checks where they
// answer the pointer, then captures them from a real window, since glass only draws on screen.
import AppKit
@testable import ShotputKit

@MainActor
func dockHarness(to path: String) {
    NSApplication.shared.setActivationPolicy(.accessory)
    var failures = 0
    func expect(_ condition: Bool, _ label: String) {
        print("  \(condition ? "ok  " : "FAIL") \(label)")
        if !condition { failures += 1 }
    }
    func run(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    let sizes = [CGSize(width: 248, height: 160), CGSize(width: 224, height: 124)]
    let gap: CGFloat = 20
    var checks: [() -> Void] = []
    let root = NSView(frame: CGRect(x: 0, y: 0, width: 4 * (248 + gap) + gap, height: 160 + 124 + gap * 3))
    root.wantsLayer = true
    root.layer?.backgroundColor = rgb(0xD8D4CC)
    for (row, size) in sizes.enumerated() {
        for column in 0 ..< 4 {
            let card = NSView(frame: CGRect(
                x: gap + CGFloat(column) * (248 + gap), y: row == 0 ? gap * 2 + 124 : gap, width: size.width, height: size.height
            ))
            card.wantsLayer = true
            card.layer?.cornerRadius = Metrics.chipRadius
            card.layer?.masksToBounds = true
            card.layer?.contents = bitmap(width: Int(size.width) * 2, height: Int(size.height) * 2) { ctx in
                ctx.setFillColor(rgb(column == 3 ? 0x1E1E22 : 0xFBFBF9))
                ctx.fill(CGRect(x: 0, y: 0, width: 600, height: 400))
                for line in 0 ..< 14 {
                    ctx.setFillColor(rgb([0x1F6FE5, 0xB7B2A8, 0xE5484D, 0x8E8A82][line % 4]))
                    ctx.fill(CGRect(x: 24, y: 12 + line * 23, width: 140 + (line * 67) % 260, height: 9))
                }
            }
            root.addSubview(card)
            var actions: [PreviewAction] = []
            var closes = 0
            let dock = PreviewDockHost(onAction: { actions.append($0) }, onClose: { closes += 1 })
            dock.frame = card.bounds
            card.addSubview(dock)

            let layout = PreviewDockLayout(size: size)
            let second = CGPoint(x: layout.dock.minX + layout.center(of: 1), y: layout.dock.midY)
            func hits(_ p: CGPoint) -> Bool { dock.hitTest(dock.convert(p, to: card)) != nil }
            if column == 0 {
                expect(!hits(second), "hidden controls let clicks through at \(Int(size.width))")
                expect(layout.cell >= 38 && layout.close.maxY < layout.dock.minY - 28 + 22, "targets are big and clear of each other, cell \(layout.cell)")
            }
            dock.model.isVisible = true
            if column == 0 {
checks.append { expect(hits(second) && hits(CGPoint(x: layout.close.midX, y: layout.close.midY)) && !hits(CGPoint(x: size.width / 2, y: 20)),
                                       "the controls take clicks and the card around them doesn't") }
                expect(layout.index(at: layout.center(of: 4)) == 4 && layout.index(at: -5) == 0, "the pointer maps to the action under it")
            }
            switch column {
            case 1, 3: dock.point(at: CGPoint(x: layout.dock.minX + layout.center(of: column), y: layout.dock.midY))
            case 2:
                dock.model.copied = true
                dock.point(at: second)
            default: break
            }
        }
    }
    // Every icon that stands in a row looks as big as the others, in the middle of its space.
    let start = Date()
    let names = PreviewAction.allCases.map(\.icon.rawValue) + PinStore.Pin.Kind.allCases.map(\.symbol)
        + ["checkmark", "xmark", "viewfinder", "macwindow", "text.viewfinder", "checkmark.circle", "trash", "pin.slash"]
    for name in names { _ = SymbolInk.of(name, weight: .medium) }
    print("  measured \(names.count) icons in \(Int(Date().timeIntervalSince(start) * 1000)) ms")
    for name in names {
        guard let ink = SymbolInk.bounds(of: EvenIcon(name, size: 17), side: 40, scale: 8) else {
            expect(false, "\(name) draws")
            continue
        }
        let off = max(abs(ink.midX - 20), abs(ink.midY - 20))
        let looks = (ink.width * ink.height).squareRoot()
        expect(off < 0.3 && looks > 15 && looks < 17.5 && max(ink.width, ink.height) < 20.9,
               "\(name) is centered and even: off \(String(format: "%.2f", off)), looks \(String(format: "%.1f", looks)), font \(String(format: "%.1f", EvenIcon(name, size: 17).fitted.fontSize))")
    }
    let panel = NSPanel(contentRect: root.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    panel.contentView = root
    panel.level = .floating
    panel.center()
    panel.orderFrontRegardless()
    run(1)
    checks.forEach { $0() }
    let capture = Process()
    capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    capture.arguments = ["-x", "-o", "-l", "\(panel.windowNumber)", path]
    try? capture.run()
    while capture.isRunning { run(0.05) }
    expect(capture.terminationStatus == 0, "captured the window")
    print(failures == 0 ? "all checks passed" : "\(failures) check(s) failed")
}
