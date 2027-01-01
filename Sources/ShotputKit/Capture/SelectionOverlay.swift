import AppKit

/// Full-screen selection UI over a frozen still of each display. Because the screen is frozen,
/// menus and hover states survive, and the crop is exactly the pixels you were looking at.
@MainActor
final class SelectionOverlay {
    enum Mode: CaseIterable {
        case area, window, screen

        var title: String {
            switch self {
            case .area: L("Area")
            case .window: L("Window")
            case .screen: L("Screen")
            }
        }

        var icon: Icon {
            switch self {
            case .area: .areaDashed
            case .window: .window
            case .screen: .screen
            }
        }
    }

    enum Outcome {
        /// `rect` is in the shot's screen-local, bottom-left point coordinates.
        case area(rect: CGRect, shot: DisplayShot)
        case window(WindowInfo, shot: DisplayShot)
        case screen(DisplayShot)
        /// The colour under the pointer, picked with C.
        case color(Ink)
        case cancelled
    }

    private(set) var mode: Mode
    private var panels: [NSPanel] = []
    private var views: [OverlayView] = []
    var completion: ((Outcome) -> Void)?
    var onModeChange: ((Mode) -> Void)?
    /// What the selection is for. Kept through a change of mode, so the label beside the pointer
    /// says it.
    var purpose = CaptureCoordinator.Purpose.image

    init(mode: Mode) { self.mode = mode }

    func present(shots: [DisplayShot], windows: [WindowInfo], completion: @escaping (Outcome) -> Void) {
        self.completion = completion
        let showHint = Settings.shared.consumeOverlayHint()

        for shot in shots {
            let frame = shot.screen.frame
            let panel = OverlayPanel(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
            panel.level = .screenSaver
            panel.isOpaque = true
            panel.hasShadow = false
            panel.animationBehavior = .none
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            panel.acceptsMouseMovedEvents = true

            let local = windows.map {
                WindowInfo(id: $0.id, frame: $0.frame.offsetBy(dx: -frame.minX, dy: -frame.minY), ownerName: $0.ownerName)
            }
            let visible = shot.screen.visibleFrame.offsetBy(dx: -frame.minX, dy: -frame.minY)
            let view = OverlayView(overlay: self, shot: shot, windows: local, visibleFrame: visible, showHint: showHint)
            panel.contentView = view
            panel.setFrame(frame, display: true)
            panels.append(panel)
            views.append(view)
        }

        NSApp.activate()
        let mouse = NSEvent.mouseLocation
        var keyed = false
        for (panel, view) in zip(panels, views) {
            panel.orderFrontRegardless()
            if !keyed, NSMouseInRect(mouse, panel.frame, false) {
                keyed = true
                panel.makeKeyAndOrderFront(nil)
                panel.makeFirstResponder(view)
                view.pointerMoved(to: view.convert(panel.convertPoint(fromScreen: mouse), from: nil))
            }
        }
        // The pointer can sit on a display with no still (one that just appeared): some panel
        // must still hold the keyboard, or Esc would have nowhere to go.
        if !keyed, let panel = panels.first, let view = views.first {
            panel.makeKeyAndOrderFront(nil)
            panel.makeFirstResponder(view)
        }
        // Esc always backs out, even if another app kept the keyboard as the selection opened.
        escapeMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return }
            MainActor.assumeIsolated { self?.cancel() }
        }
    }

    private var escapeMonitor: Any?

    func setMode(_ next: Mode) {
        guard next != mode else { return }
        mode = next
        onModeChange?(next)
        views.forEach { $0.modeDidChange() }
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: next.title, .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }

    /// The next mode along, or the one before, going round at the ends.
    func cycleMode(backward: Bool = false) {
        let all = Mode.allCases
        let index = all.firstIndex(of: mode) ?? 0
        setMode(all[(index + (backward ? all.count - 1 : 1)) % all.count])
    }

    /// Captures the display under the pointer from the still already on screen.
    func finishWithScreen() {
        guard let view = views.first(where: \.hasPointer) ?? views.first else { return }
        finish(.screen(view.shot))
    }

    func finish(_ outcome: Outcome) {
        guard let completion else { return }
        self.completion = nil
        if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
        escapeMonitor = nil
        panels.forEach { $0.orderOut(nil) }
        panels.removeAll()
        views.removeAll()
        completion(outcome)
    }

    func cancel() { finish(.cancelled) }
}

private final class OverlayPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

final class OverlayView: NSView {
    private static let snapDistance: CGFloat = 7
    private static let loupeSize: CGFloat = 116
    /// The zoom the loupe is drawn at now. Settings holds the choice; scrolling changes it.
    private var loupeZoom: CGFloat = 0

    private unowned let overlay: SelectionOverlay
    let shot: DisplayShot
    private let windows: [WindowInfo]
    private let visibleFrame: CGRect

    private let dim = CAShapeLayer()
    private let outline = CAShapeLayer()
    private let horizontalGuide = CALayer()
    private let verticalGuide = CALayer()
    private let loupe = CALayer()
    private let loupeClip = CALayer()
    private let loupeImage = CALayer()
    private let reticle = CAShapeLayer()
    private let badge = CALayer()
    private let badgeText = CATextLayer()
    private let hint = CALayer()
    /// Rides beside the pointer while picking a window: what to do next.
    private let pointerTag = CALayer()
    private let pointerTagText = CATextLayer()

    /// The shape a selection is held to. R goes round them; kept for the next selection.
    static var ratio = Ratio.free

    enum Ratio: CaseIterable {
        case free, square, standard, wide, tall

        /// Width over height.
        var value: CGFloat? {
            switch self {
            case .free: nil
            case .square: 1
            case .standard: 4 / 3
            case .wide: 16 / 9
            case .tall: 9 / 16
            }
        }

        var title: String {
            switch self {
            case .free: L("Any shape")
            case .square: "1:1"
            case .standard: "4:3"
            case .wide: "16:9"
            case .tall: "9:16"
            }
        }

        var next: Ratio {
            let all = Self.allCases
            return all[((all.firstIndex(of: self) ?? 0) + 1) % all.count]
        }
    }

    private var anchor: CGPoint?
    private var selection: CGRect?
    private(set) var pointer = CGPoint.zero
    private var hovered: WindowInfo?
    /// Space held during a drag, which moves the selection rather than resizing it.
    private var isMovingSelection = false {
        didSet { if isMovingSelection != oldValue, anchor != nil { currentCursor.set() } }
    }
    /// Whether the pointer is on this display. The others keep their last position, which must
    /// not light up a window there.
    private(set) var hasPointer = false
    /// Set from a press on the still until its release. A press that began in another mode, or on
    /// the mode bar, captures nothing when it ends.
    private var isPressed = false
    private let modeBar: SelectionModeBar
    private let showsModeBar = Settings.shared.selectionHints != .never
    /// The colour under the crosshair, in the foot of the loupe.
    private let colorTag = CALayer()
    private let colorText = CATextLayer()

    init(overlay: SelectionOverlay, shot: DisplayShot, windows: [WindowInfo], visibleFrame: CGRect, showHint: Bool) {
        self.overlay = overlay
        self.shot = shot
        self.windows = windows
        self.visibleFrame = visibleFrame
        modeBar = SelectionModeBar(in: visibleFrame, scale: shot.scale)
        super.init(frame: CGRect(origin: .zero, size: shot.screen.frame.size))

        let root = CALayer()
        root.contents = shot.image
        root.contentsGravity = .resize
        layer = root
        wantsLayer = true
        buildLayers(in: root, showHint: showHint)

        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self
        ))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() {
        guard showsModeBar else { return addCursorRect(bounds, cursor: currentCursor) }
        // Around the mode bar rather than under it: where cursor rects overlap, neither surely wins.
        let bar = modeBar.frame
        addCursorRect(bar, cursor: .arrow)
        addCursorRect(CGRect(x: 0, y: 0, width: bounds.width, height: bar.minY), cursor: currentCursor)
        addCursorRect(CGRect(x: 0, y: bar.maxY, width: bounds.width, height: bounds.height - bar.maxY), cursor: currentCursor)
        addCursorRect(CGRect(x: 0, y: bar.minY, width: bar.minX, height: bar.height), cursor: currentCursor)
        addCursorRect(CGRect(x: bar.maxX, y: bar.minY, width: bounds.width - bar.maxX, height: bar.height), cursor: currentCursor)
    }

    /// A pointing hand where a click captures, and a crosshair for areas.
    private var currentCursor: NSCursor {
        isMovingSelection ? .closedHand : overlay.mode == .area ? .crosshair : .pointingHand
    }

    // MARK: Layers

    private func buildLayers(in root: CALayer, showHint: Bool) {
        let scale = shot.scale
        let accent = Palette.accent.cgColor

        dim.fillRule = .evenOdd
        dim.fillColor = NSColor.black.withAlphaComponent(0.3).cgColor
        dim.frame = bounds
        root.addSublayer(dim)

        outline.fillColor = nil
        outline.lineWidth = 1
        outline.shadowColor = NSColor.black.cgColor
        outline.shadowOpacity = 0.5
        outline.shadowRadius = 1.5
        outline.shadowOffset = .zero
        outline.frame = bounds
        root.addSublayer(outline)

        for guide in [horizontalGuide, verticalGuide] {
            guide.backgroundColor = NSColor.white.withAlphaComponent(0.7).cgColor
            root.addSublayer(guide)
        }

        let size = Self.loupeSize
        loupe.bounds = CGRect(x: 0, y: 0, width: size, height: size)
        loupe.cornerRadius = size / 2
        loupe.shadowColor = NSColor.black.cgColor
        loupe.shadowOpacity = 0.35
        loupe.shadowRadius = 10
        loupe.shadowOffset = CGSize(width: 0, height: -4)
        loupe.shadowPath = CGPath(ellipseIn: loupe.bounds, transform: nil)
        loupeClip.frame = loupe.bounds
        loupeClip.cornerRadius = size / 2
        loupeClip.masksToBounds = true
        loupeClip.borderColor = NSColor.white.withAlphaComponent(0.92).cgColor
        loupeClip.borderWidth = 1.5
        loupeClip.backgroundColor = NSColor.black.cgColor
        // The loupe is a second view onto the same still, scaled about the pointer.
        loupeImage.contents = shot.image
        loupeImage.contentsGravity = .resize
        loupeImage.magnificationFilter = .nearest
        loupeImage.bounds = bounds
        loupeImage.position = CGPoint(x: size / 2, y: size / 2)
        loupeClip.addSublayer(loupeImage)
        applyLoupeZoom()
        reticle.fillColor = nil
        reticle.strokeColor = accent
        reticle.lineWidth = 1
        loupeClip.addSublayer(reticle)
        colorTag.frame = CGRect(x: (size - 64) / 2, y: 11, width: 64, height: 17)
        colorTag.cornerRadius = 8.5
        colorTag.backgroundColor = NSColor(hex: 0x191917, alpha: 0.82).cgColor
        colorText.font = NSFont.monospacedSystemFont(ofSize: 10, weight: .medium)
        colorText.fontSize = 10
        colorText.foregroundColor = NSColor.white.cgColor
        colorText.alignmentMode = .center
        colorText.contentsScale = scale
        colorText.frame = CGRect(x: 0, y: 2, width: 64, height: 13)
        colorTag.addSublayer(colorText)
        loupeClip.addSublayer(colorTag)
        loupe.addSublayer(loupeClip)
        root.addSublayer(loupe)

        badge.backgroundColor = NSColor(hex: 0x191917, alpha: 0.82).cgColor
        badge.cornerRadius = 6
        badge.cornerCurve = .continuous
        badgeText.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        badgeText.fontSize = 11
        badgeText.foregroundColor = NSColor.white.cgColor
        badgeText.alignmentMode = .center
        badgeText.contentsScale = scale
        badge.addSublayer(badgeText)
        badge.isHidden = true
        root.addSublayer(badge)

        pointerTag.backgroundColor = NSColor(hex: 0x191917, alpha: 0.86).cgColor
        pointerTag.cornerRadius = 8
        pointerTag.cornerCurve = .continuous
        pointerTag.borderWidth = 1
        pointerTag.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
        pointerTagText.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        pointerTagText.fontSize = 12
        pointerTagText.foregroundColor = NSColor.white.cgColor
        pointerTagText.alignmentMode = .center
        pointerTagText.contentsScale = scale
        pointerTag.addSublayer(pointerTagText)
        pointerTag.isHidden = true
        root.addSublayer(pointerTag)

        if showHint {
            let text = CATextLayer()
            let string = L("Drag an area, or click a window. Tab switches mode, R keeps a shape, C copies a colour, Esc cancels.")
            let font = NSFont.systemFont(ofSize: 13, weight: .medium)
            let width = ceil((string as NSString).size(withAttributes: [.font: font]).width)
            text.string = string
            text.font = font
            text.fontSize = 13
            text.foregroundColor = NSColor.white.cgColor
            text.alignmentMode = .center
            text.contentsScale = scale
            text.frame = CGRect(x: 16, y: 8, width: width, height: 18)
            hint.backgroundColor = NSColor(hex: 0x191917, alpha: 0.82).cgColor
            hint.cornerRadius = 17
            hint.frame = CGRect(x: (bounds.width - width - 32) / 2, y: visibleFrame.minY + (showsModeBar ? 80 : 32), width: width + 32, height: 34)
            hint.addSublayer(text)
            root.addSublayer(hint)
        }

        root.addSublayer(modeBar.layer)

        setPointerChromeHidden(true)
        refresh()
    }

    /// Scales the loupe to the zoom in Settings, and outlines the one point under the pointer.
    private func applyLoupeZoom() {
        let zoom = Settings.shared.magnifierZoom.factor
        guard zoom != loupeZoom else { return }
        loupeZoom = zoom
        let size = Self.loupeSize
        withoutAnimation {
            loupeImage.transform = CATransform3DMakeScale(zoom, zoom, 1)
            reticle.path = CGPath(
                rect: CGRect(x: size / 2 - zoom / 2, y: size / 2 - zoom / 2, width: zoom, height: zoom), transform: nil
            )
        }
    }

    /// Scrolling while selecting zooms the loupe in or out, and remembers it for next time.
    override func scrollWheel(with event: NSEvent) {
        guard overlay.mode == .area, Settings.shared.showsMagnifier, !loupe.isHidden else { return }
        // Trackpads send a stream of small deltas; take one step per gesture's worth of scroll.
        scrollAccumulator += event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 10
        guard abs(scrollAccumulator) >= 12 else { return }
        let levels = Settings.MagnifierZoom.allCases
        let index = levels.firstIndex(of: Settings.shared.magnifierZoom) ?? 1
        let next = scrollAccumulator > 0 ? min(index + 1, levels.count - 1) : max(index - 1, 0)
        scrollAccumulator = 0
        Settings.shared.magnifierZoom = levels[next]
        applyLoupeZoom()
    }

    private var scrollAccumulator: CGFloat = 0

    private func setPointerChromeHidden(_ hidden: Bool) {
        withoutAnimation {
            loupe.isHidden = hidden || overlay.mode != .area || !Settings.shared.showsMagnifier
            horizontalGuide.isHidden = hidden || overlay.mode != .area || anchor != nil
            verticalGuide.isHidden = horizontalGuide.isHidden
        }
    }

    private func withoutAnimation(_ body: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body()
        CATransaction.commit()
    }

    /// Redraws the dim, outline, and size badge for the current selection or hovered window.
    private func refresh() {
        withoutAnimation {
            let path = CGMutablePath()
            path.addRect(bounds)
            var cutout: CGRect?
            var radius: CGFloat = 0

            if overlay.mode == .window, let hovered {
                cutout = hovered.frame.intersection(bounds)
                radius = 12
                // A bright ring that hugs the window with a soft glow, over a faint wash, so the
                // window reads as lifted rather than boxed.
                outline.strokeColor = NSColor.white.cgColor
                outline.lineWidth = 3
                outline.fillColor = Palette.accent.cgColor.copy(alpha: 0.08)
                outline.shadowColor = NSColor.white.cgColor
                outline.shadowOpacity = 0.55
                outline.shadowRadius = 8
                outline.shadowOffset = .zero
            } else if overlay.mode == .screen, hasPointer, !modeBar.contains(pointer) {
                cutout = bounds
                outline.strokeColor = NSColor.white.cgColor
                // Half the line falls off the display's edge.
                outline.lineWidth = 8
                outline.fillColor = nil
                outline.shadowOpacity = 0
            } else if overlay.mode == .area, let selection, selection.width > 0, selection.height > 0 {
                cutout = selection
                outline.strokeColor = NSColor.white.cgColor
                outline.lineWidth = 1
                outline.fillColor = nil
                outline.shadowOpacity = 0
            }

            if let cutout, !cutout.isNull {
                let shape = CGPath(roundedRect: cutout, cornerWidth: radius, cornerHeight: radius, transform: nil)
                path.addPath(shape)
                outline.path = shape
                showBadge(for: cutout, name: overlay.mode == .window ? hovered?.ownerName : overlay.mode == .area && Self.ratio != .free ? Self.ratio.title : nil)
            } else {
                outline.path = nil
                // Before a drag, the badge rides the crosshair to say which shape it will keep.
                if overlay.mode == .area, hasPointer, Self.ratio != .free {
                    showBadge(for: CGRect(x: pointer.x - 20, y: pointer.y, width: 0, height: 0), text: Self.ratio.title)
                } else {
                    badge.isHidden = true
                }
            }
            dim.path = path
            updatePointerTag()
            // Out of the way while dragging, and only on the display being pointed at.
            modeBar.layer.isHidden = !showsModeBar || !hasPointer || anchor != nil
            modeBar.update(selected: overlay.mode, hovered: modeBar.mode(at: pointer))
        }
    }

    private func updatePointerTag() {
        guard overlay.mode != .area, hasPointer, bounds.contains(pointer), !modeBar.contains(pointer) else {
            pointerTag.isHidden = true
            return
        }
        let string = overlay.mode == .window && hovered == nil ? L("Move to a window") : overlay.purpose.clickHint
        if pointerTagText.string as? String != string {
            let font = NSFont.systemFont(ofSize: 12, weight: .semibold)
            let width = ceil((string as NSString).size(withAttributes: [.font: font]).width) + 20
            pointerTag.bounds = CGRect(x: 0, y: 0, width: width, height: 26)
            pointerTagText.frame = CGRect(x: 0, y: 5, width: width, height: 16)
            pointerTagText.string = string
        }
        // Below and right of the hand, clear of the fingertip, kept on screen.
        let size = pointerTag.bounds.size
        var origin = CGPoint(x: pointer.x + 10, y: pointer.y - 30 - size.height)
        if origin.x + size.width > bounds.width - 4 { origin.x = pointer.x - 10 - size.width }
        if origin.y < 4 { origin.y = pointer.y + 24 }
        pointerTag.frame = CGRect(origin: origin, size: size)
        pointerTag.isHidden = false
    }

    private func showBadge(for rect: CGRect, name: String? = nil, text: String? = nil) {
        let dimensions = "\(Int(rect.width)) × \(Int(rect.height))"
        let string = text ?? name.map { "\($0)  \(dimensions)" } ?? dimensions
        let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        let textWidth = ceil((string as NSString).size(withAttributes: [.font: font]).width)
        let size = CGSize(width: textWidth + 14, height: 22)
        var origin = CGPoint(x: rect.maxX - size.width, y: rect.minY - size.height - 8)
        if origin.y < 4 { origin.y = rect.minY + 8; origin.x -= 8 }
        origin.x = max(4, min(origin.x, bounds.width - size.width - 4))
        badge.frame = CGRect(origin: origin, size: size)
        badgeText.string = string
        badgeText.frame = CGRect(x: 0, y: 3.5, width: size.width, height: 15)
        badge.isHidden = false
    }

    // MARK: Snapping

    /// Pulls the point onto nearby window and screen edges. An edge only counts where it is
    /// actually visible, so windows hidden behind others do not create phantom snaps.
    private func snapped(_ p: CGPoint, enabled: Bool) -> (point: CGPoint, x: Bool, y: Bool) {
        var result = CGPoint(x: p.x.rounded(), y: p.y.rounded())
        guard enabled, Settings.shared.snapsToEdges else { return (result.clamped(to: bounds), false, false) }
        let reach = Self.snapDistance
        var bestX = reach, bestY = reach
        var hitX = false, hitY = false

        func isFrontmost(at probe: CGPoint, index: Int) -> Bool {
            !windows[..<index].contains { $0.frame.contains(probe) }
        }

        for (index, window) in windows.enumerated() {
            let frame = window.frame
            if p.y >= frame.minY - reach, p.y <= frame.maxY + reach {
                let probeY = min(max(p.y, frame.minY + 1), frame.maxY - 1)
                for (edge, inward) in [(frame.minX, 1.0), (frame.maxX, -1.0)] where abs(edge - p.x) < bestX {
                    if isFrontmost(at: CGPoint(x: edge + inward, y: probeY), index: index) {
                        bestX = abs(edge - p.x)
                        result.x = edge
                        hitX = true
                    }
                }
            }
            if p.x >= frame.minX - reach, p.x <= frame.maxX + reach {
                let probeX = min(max(p.x, frame.minX + 1), frame.maxX - 1)
                for (edge, inward) in [(frame.minY, 1.0), (frame.maxY, -1.0)] where abs(edge - p.y) < bestY {
                    if isFrontmost(at: CGPoint(x: probeX, y: edge + inward), index: index) {
                        bestY = abs(edge - p.y)
                        result.y = edge
                        hitY = true
                    }
                }
            }
        }

        for edge in [bounds.minX, bounds.maxX, visibleFrame.minX, visibleFrame.maxX] where abs(edge - p.x) < bestX {
            bestX = abs(edge - p.x)
            result.x = edge
            hitX = true
        }
        for edge in [bounds.minY, bounds.maxY, visibleFrame.minY, visibleFrame.maxY] where abs(edge - p.y) < bestY {
            bestY = abs(edge - p.y)
            result.y = edge
            hitY = true
        }
        return (result.clamped(to: bounds), hitX, hitY)
    }

    // MARK: Pointer

    func modeDidChange() {
        anchor = nil
        selection = nil
        hovered = nil
        isPressed = false
        isMovingSelection = false
        window?.invalidateCursorRects(for: self)
        guard hasPointer else {
            setPointerChromeHidden(true)
            refresh()
            return
        }
        pointerMoved(to: pointer)
        (modeBar.contains(pointer) ? NSCursor.arrow : currentCursor).set()
    }

    func pointerMoved(to raw: CGPoint, snapping: Bool = true) {
        hasPointer = true
        let onBar = anchor == nil && modeBar.contains(raw)
        if overlay.mode != .area || onBar {
            pointer = raw
            hovered = overlay.mode == .window && !onBar ? windows.first { $0.frame.contains(raw) } : nil
            setPointerChromeHidden(true)
            refresh()
            return
        }

        let snap = snapped(raw, enabled: snapping)
        pointer = snap.point
        setPointerChromeHidden(false)
        // Another display's overlay may have changed the zoom by scrolling.
        applyLoupeZoom()
        withoutAnimation {
            let accent = Palette.accent.cgColor
            let plain = NSColor.white.withAlphaComponent(0.7).cgColor
            verticalGuide.frame = CGRect(x: pointer.x - 0.5, y: 0, width: 1, height: bounds.height)
            verticalGuide.backgroundColor = snap.x ? accent : plain
            horizontalGuide.frame = CGRect(x: 0, y: pointer.y - 0.5, width: bounds.width, height: 1)
            horizontalGuide.backgroundColor = snap.y ? accent : plain

            let size = Self.loupeSize
            let gap: CGFloat = 22
            var center = CGPoint(x: pointer.x + gap + size / 2, y: pointer.y - gap - size / 2)
            if center.x + size / 2 > bounds.maxX - 8 { center.x = pointer.x - gap - size / 2 }
            if center.y - size / 2 < bounds.minY + 8 { center.y = pointer.y + gap + size / 2 }
            // Above the pointer rather than over the mode bar.
            let square = CGRect(x: center.x - size / 2, y: center.y - size / 2, width: size, height: size)
            if anchor == nil, showsModeBar, square.intersects(modeBar.frame) { center.y = pointer.y + gap + size / 2 }
            loupe.position = center
            loupeImage.anchorPoint = CGPoint(x: pointer.x / bounds.width, y: pointer.y / bounds.height)
            if !loupe.isHidden, let ink = colorUnderPointer { colorText.string = ink.hexString }
            modeBar.layer.isHidden = !showsModeBar || anchor != nil
            modeBar.update(selected: overlay.mode, hovered: nil)
        }
        if anchor == nil, Self.ratio != .free { refresh() }
    }

    /// The pixel in the middle of the loupe.
    var colorUnderPointer: Ink? {
        let x = min(max(Int(pointer.x * shot.scale), 0), shot.image.width - 1)
        let y = min(max(Int((bounds.height - pointer.y) * shot.scale) - 1, 0), shot.image.height - 1)
        guard let pixel = shot.image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)) else { return nil }
        var rgba = [UInt8](repeating: 0, count: 4)
        let drawn = rgba.withUnsafeMutableBytes { bytes -> Bool in
            guard let ctx = CGContext(
                data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else { return false }
            ctx.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        return drawn ? Ink(hex: UInt(rgba[0]) << 16 | UInt(rgba[1]) << 8 | UInt(rgba[2])) : nil
    }

    override func mouseMoved(with event: NSEvent) {
        if window?.isKeyWindow == false {
            window?.makeKeyAndOrderFront(nil)
            window?.makeFirstResponder(self)
        }
        pointerMoved(to: convert(event.locationInWindow, from: nil), snapping: !event.modifierFlags.contains(.command))
    }

    override func mouseExited(with event: NSEvent) {
        guard anchor == nil else { return }
        hasPointer = false
        hovered = nil
        setPointerChromeHidden(true)
        refresh()
    }

    override func mouseDown(with event: NSEvent) {
        let raw = convert(event.locationInWindow, from: nil)
        if modeBar.contains(raw) {
            if let mode = modeBar.mode(at: raw) { overlay.setMode(mode) }
            return
        }
        isPressed = true
        pointerMoved(to: raw, snapping: !event.modifierFlags.contains(.command))
        guard overlay.mode == .area else { return }
        anchor = pointer
        selection = CGRect(origin: pointer, size: .zero)
        withoutAnimation { hint.opacity = 0 }
        setPointerChromeHidden(false)
        refresh()
    }

    override func mouseDragged(with event: NSEvent) {
        let raw = convert(event.locationInWindow, from: nil)
        extendSelection(to: raw, flags: event.modifierFlags, snapping: !event.modifierFlags.contains(.command))
    }

    private func extendSelection(to raw: CGPoint, flags: NSEvent.ModifierFlags, snapping: Bool) {
        guard overlay.mode == .area, let start = anchor else { return }
        let previous = pointer
        pointerMoved(to: raw, snapping: snapping)

        if isMovingSelection, let current = selection {
            // Space held: slide the whole selection, as the system screenshot tool does.
            var moved = current
            moved.origin.x = min(max(current.minX + pointer.x - previous.x, 0), bounds.width - current.width)
            moved.origin.y = min(max(current.minY + pointer.y - previous.y, 0), bounds.height - current.height)
            anchor = CGPoint(x: start.x + moved.minX - current.minX, y: start.y + moved.minY - current.minY)
            selection = moved
        } else {
            var end = pointer
            if let ratio = flags.contains(.shift) ? 1 : Self.ratio.value {
                end = corner(from: start, toward: end, ratio: ratio)
            }
            selection = CGRect(from: start, to: end)
        }
        refresh()
    }

    /// The opposite corner that keeps the ratio, no bigger than fits on the display.
    private func corner(from start: CGPoint, toward end: CGPoint, ratio: CGFloat) -> CGPoint {
        let left = end.x < start.x, down = end.y < start.y
        let room = CGSize(width: left ? start.x : bounds.width - start.x, height: down ? start.y : bounds.height - start.y)
        let width = min(max(abs(end.x - start.x), abs(end.y - start.y) * ratio), room.width, room.height * ratio)
        // Whole points, so the crop has the exact shape the badge promises.
        let whole = width.rounded(.down)
        let size = CGSize(width: whole, height: min((whole / ratio).rounded(), room.height.rounded(.down)))
        return CGPoint(x: start.x + (left ? -size.width : size.width), y: start.y + (down ? -size.height : size.height))
    }

    override func mouseUp(with event: NSEvent) {
        guard isPressed else { return }
        isPressed = false
        if overlay.mode != .area {
            captureHighlighted()
            return
        }
        defer { anchor = nil; isMovingSelection = false }
        guard let rect = selection?.integral.intersection(bounds), rect.width >= 4, rect.height >= 4 else {
            // A click with no drag takes the window under it, clean corners and all.
            if let window = windows.first(where: { $0.frame.contains(pointer) }) {
                overlay.finish(.window(global(window), shot: shot))
                return
            }
            selection = nil
            refresh()
            setPointerChromeHidden(false)
            return
        }
        overlay.finish(.area(rect: rect, shot: shot))
    }

    /// The window or display that is lit up.
    private func captureHighlighted() {
        switch overlay.mode {
        case .area: break
        case .window: if let hovered { overlay.finish(.window(global(hovered), shot: shot)) }
        case .screen: overlay.finish(.screen(shot))
        }
    }

    override func rightMouseDown(with event: NSEvent) { overlay.cancel() }

    /// The view keeps windows in its own coordinates; the capture wants them in global ones.
    private func global(_ window: WindowInfo) -> WindowInfo {
        let origin = shot.screen.frame.origin
        return WindowInfo(id: window.id, frame: window.frame.offsetBy(dx: origin.x, dy: origin.y), ownerName: window.ownerName)
    }

    // MARK: Keyboard

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53:
            overlay.cancel()
        case 49:
            guard !event.isARepeat else { return }
            if anchor != nil {
                isMovingSelection = true
            } else {
                overlay.setMode(overlay.mode == .window ? .area : .window)
            }
        case 48:
            if anchor == nil { overlay.cycleMode(backward: event.modifierFlags.contains(.shift)) }
        // 1, 2 and 3, in the order of the mode bar.
        case 18, 19, 20:
            if anchor == nil { overlay.setMode(SelectionOverlay.Mode.allCases[Int(event.keyCode) - 18]) }
        case 36, 76:
            captureHighlighted()
        case 8:
            if overlay.mode == .area, anchor == nil, let ink = colorUnderPointer { overlay.finish(.color(ink)) }
        case 15:
            guard overlay.mode == .area, !event.isARepeat else { return }
            Self.ratio = Self.ratio.next
            if anchor != nil { extendSelection(to: pointer, flags: event.modifierFlags, snapping: false) }
            refresh()
        case 123 ... 126:
            nudgePointer(event)
        default:
            break
        }
    }

    /// Arrow keys move the crosshair a point at a time, ten with Shift, for an exact corner. They
    /// work mid-drag too.
    private func nudgePointer(_ event: NSEvent) {
        guard overlay.mode == .area else { return }
        let step: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1
        var target = pointer
        switch event.keyCode {
        case 123: target.x -= step
        case 124: target.x += step
        case 125: target.y -= step
        default: target.y += step
        }
        // Short of the far edges, where the pointer would belong to the next display.
        target = target.clamped(to: bounds.insetBy(dx: 1, dy: 1))
        if anchor == nil { pointerMoved(to: target, snapping: false) } else { extendSelection(to: target, flags: [], snapping: false) }
        guard window?.isVisible == true, let primary = NSScreen.screens.first else { return }
        let origin = shot.screen.frame.origin
        CGWarpMouseCursorPosition(CGPoint(x: origin.x + pointer.x, y: primary.frame.height - origin.y - pointer.y))
        // Without this the mouse goes dead for a quarter of a second after each step.
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    override func keyUp(with event: NSEvent) {
        if event.keyCode == 49 { isMovingSelection = false }
    }
}

