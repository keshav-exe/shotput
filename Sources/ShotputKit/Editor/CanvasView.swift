import AppKit
import Combine

/// The editing surface. The screenshot lives in a GPU-backed layer and the marks are drawn in a
/// transparent view above it, so dragging a mark never redraws the screenshot.
final class CanvasView: NSView, NSTextViewDelegate, NSMenuItemValidation {
    private enum Drag {
        case none
        /// Moving marks: where the drag began, how far they've moved so far, and the frame
        /// around them when it began, for lining it up with other marks.
        case move(ids: Set<UUID>, start: CGPoint, applied: CGPoint, frame: CGRect)
        /// A selection box, adding to what was selected when shift is held.
        case marquee(start: CGPoint, current: CGPoint, initial: [UUID])
        /// Space-drag: the scroll position and the pointer, in window coordinates, at the start.
        case pan(start: CGPoint, origin: CGPoint)
        case rect(id: UUID, anchor: CGPoint, creating: Bool)
        case endpoint(id: UUID, movesStart: Bool, creating: Bool)
        case bend(id: UUID)
        case textWidth(id: UUID)
        case pen(id: UUID)
        case marker(id: UUID, start: CGPoint)
        case cropNew(anchor: CGPoint)
        case cropMove(start: CGPoint, original: CGRect)
        case cropResize(handle: CropHandle, original: CGRect)
    }

    /// One of the crop box's eight handles: -1, 0, or 1 along each axis.
    private struct CropHandle {
        let x: Int
        let y: Int

        static let all: [CropHandle] = [(-1, -1), (0, -1), (1, -1), (1, 0), (1, 1), (0, 1), (-1, 1), (-1, 0)]
            .map { CropHandle(x: $0.0, y: $0.1) }

        func point(in rect: CGRect) -> CGPoint {
            CGPoint(x: rect.midX + CGFloat(x) * rect.width / 2, y: rect.midY + CGFloat(y) * rect.height / 2)
        }
    }

    let model: EditorModel
    var onDone: (() -> Void)?
    /// Esc with nothing left to clear.
    var onEscape: (() -> Void)?

    private let renderer = AnnotationRenderer()
    private let baseView = NSView()
    /// Highlighter strokes, multiplied into the screenshot below by Core Animation so text under
    /// them stays dark, the way ink from a real highlighter does.
    private let markers = MarkView()
    /// A checkerboard where the canvas runs past the image, the way design apps show transparency.
    private let transparency = MarkView()
    private let marks = MarkView()
    private var drag = Drag.none
    private var clickedAreaMark: UUID?
    /// The mark an option-drag copied, the copy, and where the drag began.
    private var duplicatedFrom: (original: UUID, copy: UUID, start: CGPoint)?
    /// Lines shown while a moved mark lines up with another, or with the image: x positions of
    /// vertical guides and y positions of horizontal ones.
    private var guides: (xs: [CGFloat], ys: [CGFloat]) = ([], [])
    private var textEditor: NSTextView?
    /// Typing undo for the open text field alone. On the window's shared stack, its steps would
    /// outlive the field and point at a freed text view once Esc or Return closed it.
    private var textUndo: UndoManager?
    /// The text being typed: which mark (nil for a new one), where, its style, and the width it
    /// wraps at. `autoWrap` means the width only keeps it on the image, so text that never
    /// reached the edge is saved without one.
    private var editing: (id: UUID?, origin: CGPoint, style: MarkStyle, wrap: CGFloat?, autoWrap: Bool)?
    private var edges: (base: ObjectIdentifier, xs: [CGFloat], ys: [CGFloat])?
    private var lastTool: Tool?
    private var subscriptions = Set<AnyCancellable>()

    init(model: EditorModel) {
        self.model = model
        super.init(frame: CGRect(origin: .zero, size: model.size))
        wantsLayer = true
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.14
        layer?.shadowRadius = 14
        layer?.shadowOffset = CGSize(width: 0, height: -4)
        // Marks drawn past the image's edge show there, not cut off at the canvas.
        clipsToBounds = false

        transparency.draw = { [unowned self] ctx in self.drawTransparency(ctx) }
        addSubview(transparency)

        baseView.wantsLayer = true
        baseView.layer?.contentsGravity = .resize
        baseView.layer?.magnificationFilter = .nearest
        baseView.layer?.minificationFilter = .trilinear
        addSubview(baseView)

        markers.wantsLayer = true
        markers.layerUsesCoreImageFilters = true
        markers.layer?.compositingFilter = CIFilter(name: "CIMultiplyBlendMode")
        markers.draw = { [unowned self] ctx in self.drawMarkers(ctx) }
        addSubview(markers)

        marks.draw = { [unowned self] ctx in self.drawMarks(ctx) }
        addSubview(marks)
        syncWithModel()

        model.objectWillChange
            .sink { [weak self] in DispatchQueue.main.async { self?.syncWithModel() } }
            .store(in: &subscriptions)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    private var zoom: CGFloat { enclosingScrollView?.magnification ?? 1 }
    private var imageBounds: CGRect { CGRect(origin: .zero, size: model.size) }

    private func syncWithModel() {
        if frame.size != model.size {
            setFrameSize(model.size)
            enclosingScrollView?.reflectScrolledClipView(enclosingScrollView!.contentView)
        }
        baseView.frame = bounds
        layOutDrawingArea()
        if baseView.layer?.contents as AnyObject? !== model.base {
            baseView.layer?.contents = model.base
        }
        layer?.shadowPath = CGPath(rect: bounds, transform: nil)
        if lastTool != model.tool {
            lastTool = model.tool
            window?.invalidateCursorRects(for: self)
            if let clip = superview { window?.invalidateCursorRects(for: clip) }
        }
        if case .none = drag { settleScroll() }
        marks.needsDisplay = true
        markers.needsDisplay = true
    }

    /// The cursor over the canvas, and over the space around it, where marks can be drawn too.
    var cursor: NSCursor { model.tool == .select || model.crop != nil ? .arrow : .crosshair }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: model.crop == nil ? cursor : .crosshair)
    }

    // MARK: Drawing past the edge

    /// The image plus any marks drawn past its edge, in canvas coordinates.
    var contentRect: CGRect { model.canvas }

    private var lastDrawingArea = CGRect.null
    private var lastCanvas = CGRect.null

    /// Sizes the mark layers to cover everything that can be seen, so a mark can be drawn into
    /// the space around the image. Each layer's own coordinates stay the image's.
    private func layOutDrawingArea() {
        var area = bounds.union(contentRect)
        if let clip = enclosingScrollView?.contentView { area = area.union(convert(clip.bounds, from: clip)) }
        area = area.integral
        if area != lastDrawingArea {
            lastDrawingArea = area
            for view in [markers, marks] {
                view.frame = area
                view.setBoundsOrigin(area.origin)
            }
        }
        let canvas = contentRect
        if canvas != lastCanvas {
            lastCanvas = canvas
            transparency.isHidden = canvas == imageBounds
            transparency.frame = canvas.integral
            transparency.setBoundsOrigin(canvas.integral.origin)
            transparency.needsDisplay = true
        }
    }

    /// Lets the scroll view take in marks past the edge, once a drag is over so nothing moves
    /// under the pointer mid-stroke.
    private func settleScroll() {
        guard let clip = enclosingScrollView?.contentView else { return }
        let settled = clip.constrainBoundsRect(clip.bounds)
        if settled.origin != clip.bounds.origin {
            clip.setBoundsOrigin(settled.origin)
            enclosingScrollView?.reflectScrolledClipView(clip)
        }
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        guard let clip = superview as? NSClipView else { return }
        clip.postsBoundsChangedNotifications = true
        clip.postsFrameChangedNotifications = true
        for name in [NSView.boundsDidChangeNotification, NSView.frameDidChangeNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(visibleAreaChanged), name: name, object: clip)
        }
    }

    private var lastTransparencyZoom: CGFloat = 0

    @objc private func visibleAreaChanged() {
        layOutDrawingArea()
        // The checks stay the same size on screen at any zoom.
        if zoom != lastTransparencyZoom, !transparency.isHidden {
            lastTransparencyZoom = zoom
            transparency.needsDisplay = true
        }
    }

    private func drawTransparency(_ ctx: CGContext) {
        let canvas = contentRect
        guard canvas != imageBounds else { return }
        let cell = 8 / zoom
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        ctx.saveGState()
        ctx.addRect(canvas)
        ctx.addRect(imageBounds)
        ctx.clip(using: .evenOdd)
        ctx.setFillColor(NSColor(white: dark ? 0.2 : 1, alpha: 1).cgColor)
        ctx.fill(canvas)
        ctx.setFillColor(NSColor(white: dark ? 0.27 : 0.9, alpha: 1).cgColor)
        let columns = Int((canvas.width / cell).rounded(.up)), rows = Int((canvas.height / cell).rounded(.up))
        for row in 0 ..< rows {
            for column in 0 ..< columns where (row + column) % 2 == 0 {
                ctx.fill(CGRect(x: canvas.minX + CGFloat(column) * cell, y: canvas.minY + CGFloat(row) * cell, width: cell, height: cell))
            }
        }
        ctx.restoreGState()
    }

    // MARK: Drawing

    private func drawMarkers(_ ctx: CGContext) {
        renderer.draw(model.annotations, base: model.base, scale: model.scale, zoom: zoom, in: ctx, pass: .markers)
    }

    private func drawMarks(_ ctx: CGContext) {
        let visible = model.annotations.filter { $0.id != editing?.id }
        renderer.draw(visible, base: model.base, scale: model.scale, zoom: zoom, in: ctx, pass: .marks)
        drawSelection(ctx)
        drawGuides(ctx)
        drawMarquee(ctx)
        drawMeasurement(ctx)
        drawCrop(ctx)
    }

    private func drawSelection(_ ctx: CGContext) {
        guard model.crop == nil, let selected = model.selected, selected.id != editing?.id else { return }
        let unit = 1 / zoom
        let accent = Palette.accent.cgColor
        ctx.saveGState()
        ctx.setStrokeColor(accent)
        ctx.setLineWidth(unit)

        // With several selected, each gets an outline and none gets handles.
        let marks = model.selectedMarks
        if marks.count > 1 {
            ctx.setLineDash(phase: 0, lengths: [4 * unit, 3 * unit])
            for mark in marks {
                let outline = mark.frame.insetBy(dx: -4 * unit, dy: -4 * unit)
                ctx.addPath(CGPath(roundedRect: outline, cornerWidth: 3 * unit, cornerHeight: 3 * unit, transform: nil))
            }
            ctx.strokePath()
            ctx.restoreGState()
            return
        }

        func handle(_ p: CGPoint) {
            let r = 4.5 * unit
            let circle = CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2)
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -0.5), blur: 2, color: NSColor.black.withAlphaComponent(0.3).cgColor)
            ctx.setFillColor(.white)
            ctx.fillEllipse(in: circle)
            ctx.restoreGState()
            ctx.setLineWidth(1.5 * unit)
            ctx.strokeEllipse(in: circle)
        }

        if let ends = selected.endpoints {
            handle(ends.from)
            handle(ends.to)
            // The bend handle is smaller and filled, so it reads as "shape this" rather than "move an end".
            if let middle = selected.bendHandle, ends.from.distance(to: ends.to) > 28 / zoom {
                let r = 3.5 * unit
                let dot = CGRect(x: middle.x - r, y: middle.y - r, width: r * 2, height: r * 2)
                ctx.saveGState()
                ctx.setShadow(offset: CGSize(width: 0, height: -0.5), blur: 2, color: NSColor.black.withAlphaComponent(0.3).cgColor)
                ctx.setFillColor(selected.bend == nil ? .white : accent)
                ctx.fillEllipse(in: dot)
                ctx.restoreGState()
                ctx.setLineWidth(1.5 * unit)
                ctx.setStrokeColor(selected.bend == nil ? accent : .white)
                ctx.strokeEllipse(in: dot)
            }
        } else if let rect = selected.resizableRect {
            ctx.stroke(rect)
            rect.corners.forEach(handle)
        } else {
            let outline = selected.frame.insetBy(dx: -4 * unit, dy: -4 * unit)
            ctx.saveGState()
            ctx.setLineDash(phase: 0, lengths: [4 * unit, 3 * unit])
            ctx.addPath(CGPath(roundedRect: outline, cornerWidth: 4 * unit, cornerHeight: 4 * unit, transform: nil))
            ctx.strokePath()
            ctx.restoreGState()
            if let point = widthHandle(of: selected) { handle(point) }
        }
        ctx.restoreGState()
    }

    private func drawGuides(_ ctx: CGContext) {
        guard !guides.xs.isEmpty || !guides.ys.isEmpty else { return }
        // Across the canvas and a little past it, not over the toolbar and bar.
        let area = contentRect.insetBy(dx: -24 / zoom, dy: -24 / zoom)
        ctx.saveGState()
        ctx.setStrokeColor(NSColor.systemPink.cgColor)
        ctx.setLineWidth(1 / zoom)
        for x in guides.xs { ctx.strokeLineSegments(between: [CGPoint(x: x, y: area.minY), CGPoint(x: x, y: area.maxY)]) }
        for y in guides.ys { ctx.strokeLineSegments(between: [CGPoint(x: area.minX, y: y), CGPoint(x: area.maxX, y: y)]) }
        ctx.restoreGState()
    }

    private func drawMarquee(_ ctx: CGContext) {
        guard case let .marquee(start, current, _) = drag else { return }
        let rect = CGRect(from: start, to: current)
        ctx.saveGState()
        ctx.setFillColor(Palette.accent.cgColor.copy(alpha: 0.1) ?? .clear)
        ctx.fill(rect)
        ctx.setStrokeColor(Palette.accent.cgColor)
        ctx.setLineWidth(1 / zoom)
        ctx.stroke(rect)
        ctx.restoreGState()
    }

    /// The size of a shape, or the length of a line, while it's drawn or reshaped, in pixels.
    private func drawMeasurement(_ ctx: CGContext) {
        let label: String
        let anchor: CGPoint
        switch drag {
        case let .rect(id, _, _):
            guard let frame = model.annotations.first(where: { $0.id == id })?.frame else { return }
            label = String(format: L("%d × %d px"), Int((frame.width * model.scale).rounded()), Int((frame.height * model.scale).rounded()))
            anchor = CGPoint(x: frame.maxX, y: frame.maxY)
        case let .endpoint(id, movesStart, _):
            guard let ends = model.annotations.first(where: { $0.id == id })?.endpoints else { return }
            label = String(format: L("%d px"), Int((ends.from.distance(to: ends.to) * model.scale).rounded()))
            anchor = movesStart ? ends.from : ends.to
        default:
            return
        }
        let unit = 1 / zoom
        let text = NSAttributedString(string: label, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11 * unit, weight: .medium), .foregroundColor: NSColor.white,
        ])
        let size = text.size()
        let pill = CGRect(x: anchor.x + 10 * unit, y: anchor.y + 10 * unit, width: size.width + 12 * unit, height: size.height + 6 * unit)
        ctx.saveGState()
        ctx.addPath(CGPath(roundedRect: pill, cornerWidth: pill.height / 2, cornerHeight: pill.height / 2, transform: nil))
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.72).cgColor)
        ctx.fillPath()
        text.draw(at: CGPoint(x: pill.minX + 6 * unit, y: pill.minY + 3 * unit))
        ctx.restoreGState()
    }

    /// Text's wrap handle, on the middle of its right edge.
    private func widthHandle(of annotation: Annotation) -> CGPoint? {
        guard case .text = annotation.kind else { return nil }
        let frame = annotation.frame
        return CGPoint(x: frame.maxX + 4 / zoom, y: frame.midY)
    }

    private func drawCrop(_ ctx: CGContext) {
        guard let box = model.crop?.rect else { return }
        let unit = 1 / zoom
        ctx.saveGState()
        ctx.addRect(imageBounds.insetBy(dx: -2000, dy: -2000))
        ctx.addRect(box)
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.5).cgColor)
        ctx.fillPath(using: .evenOdd)

        // Rule of thirds.
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.45).cgColor)
        ctx.setLineWidth(unit)
        for i in 1 ... 2 {
            let x = box.minX + box.width * CGFloat(i) / 3
            let y = box.minY + box.height * CGFloat(i) / 3
            ctx.strokeLineSegments(between: [CGPoint(x: x, y: box.minY), CGPoint(x: x, y: box.maxY),
                                             CGPoint(x: box.minX, y: y), CGPoint(x: box.maxX, y: y)])
        }
        ctx.setStrokeColor(.white)
        ctx.stroke(box, width: unit)

        // Corner brackets and edge bars, drawn just inside the box so they stay on the image.
        let arm = min(18 * unit, box.width / 3, box.height / 3)
        let thick = 3 * unit
        ctx.setShadow(offset: .zero, blur: 3, color: NSColor.black.withAlphaComponent(0.45).cgColor)
        ctx.setFillColor(.white)
        for handle in CropHandle.all {
            let p = handle.point(in: box)
            if handle.x != 0, handle.y != 0 {
                let sx = CGFloat(-handle.x), sy = CGFloat(-handle.y)
                ctx.fill(CGRect(x: min(p.x, p.x + sx * arm), y: min(p.y, p.y + sy * thick), width: arm, height: thick))
                ctx.fill(CGRect(x: min(p.x, p.x + sx * thick), y: min(p.y, p.y + sy * arm), width: thick, height: arm))
            } else if handle.x == 0 {
                let sy = CGFloat(-handle.y)
                ctx.fill(CGRect(x: p.x - arm / 2, y: min(p.y, p.y + sy * thick), width: arm, height: thick))
            } else {
                let sx = CGFloat(-handle.x)
                ctx.fill(CGRect(x: min(p.x, p.x + sx * thick), y: p.y - arm / 2, width: thick, height: arm))
            }
        }
        ctx.restoreGState()
    }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        if textEditor != nil {
            commitText()
            return
        }
        window?.makeFirstResponder(self)
        let p = convert(event.locationInWindow, from: nil)

        // Hold Space and drag to move around a zoomed-in image.
        if CGEventSource.keyState(.combinedSessionState, key: 49), let clip = enclosingScrollView?.contentView {
            drag = .pan(start: event.locationInWindow, origin: clip.bounds.origin)
            NSCursor.closedHand.set()
            return
        }

        if let box = model.crop?.rect {
            let reach = 10 / zoom
            if let handle = CropHandle.all.first(where: { $0.point(in: box).distance(to: p) <= reach }) {
                drag = .cropResize(handle: handle, original: box)
            } else if box.contains(p) {
                drag = .cropMove(start: p, original: box)
            } else {
                drag = .cropNew(anchor: snapped(p.clamped(to: imageBounds), event))
            }
            return
        }

        model.beginGesture()

        if let selected = model.selected, model.selectedIDs.count == 1 {
            let reach = 9 / zoom
            if let ends = selected.endpoints {
                if p.distance(to: ends.to) <= reach {
                    drag = .endpoint(id: selected.id, movesStart: false, creating: false)
                    return
                }
                if p.distance(to: ends.from) <= reach {
                    drag = .endpoint(id: selected.id, movesStart: true, creating: false)
                    return
                }
                if let middle = selected.bendHandle, p.distance(to: middle) <= reach {
                    // Double click a bent line to straighten it again.
                    if event.clickCount == 2 {
                        model.replace(selected.id) { var copy = $0; copy.bend = nil; return copy }
                        return
                    }
                    drag = .bend(id: selected.id)
                    return
                }
            } else if let point = widthHandle(of: selected), p.distance(to: point) <= reach {
                // Double click the handle to unwrap the text again.
                if event.clickCount == 2 {
                    model.replace(selected.id) { var copy = $0; copy.wrapWidth = nil; return copy }
                    return
                }
                drag = .textWidth(id: selected.id)
                return
            } else if let rect = selected.resizableRect {
                let corners = rect.corners
                if let index = corners.firstIndex(where: { p.distance(to: $0) <= reach }) {
                    drag = .rect(id: selected.id, anchor: corners[(index + 2) % 4], creating: false)
                    return
                }
            }
        }

        clickedAreaMark = nil
        if let hit = model.annotations.last(where: { $0.hitTest(p, tolerance: 6 / zoom) }) {
            // Solid marks only grab by their edge, or once selected. Otherwise nothing could be
            // drawn or typed on top of a redaction or highlight. A plain click inside still
            // selects, and the select tool grabs anything.
            let grabs = model.tool == .select || !hit.coversArea || hit.id == model.selectedID
                || hit.hitsOutline(p, tolerance: 6 / zoom)
            if grabs {
                if event.modifierFlags.contains(.shift) {
                    // Shift-click adds to the selection or takes the mark out of it.
                    model.toggleSelection(hit.id)
                    if model.selectedIDs.contains(hit.id) { drag = moveDrag(model.selectedIDs, from: p) }
                    return
                }
                // Grabbing one of several selected marks moves them all.
                if !model.selectedIDs.contains(hit.id) || model.selectedIDs.count == 1 { model.selectedID = hit.id }
                if event.clickCount == 2, case let .text(origin, _) = hit.kind {
                    model.selectedID = hit.id
                    beginTextEditing(at: origin, existing: hit)
                } else if event.modifierFlags.contains(.option), let copy = model.duplicate(hit.id, offset: .zero) {
                    // Option-drag leaves the original where it was and moves a copy.
                    model.selectedID = copy
                    duplicatedFrom = (original: hit.id, copy: copy, start: p)
                    drag = moveDrag([copy], from: p)
                } else {
                    drag = moveDrag(model.selectedIDs, from: p)
                }
                return
            }
            clickedAreaMark = hit.id
        }

        let initial = event.modifierFlags.contains(.shift) ? model.selectedMarks.map(\.id) : []
        model.selectedID = nil
        // Redaction and spotlight work on the image's pixels, so they start on it. Everything
        // else can start in the space around it and take the canvas along.
        let start = [.redact, .spotlight].contains(model.tool) ? p.clamped(to: imageBounds) : p

        func create(_ kind: Annotation.Kind) -> UUID {
            let annotation = model.make(kind)
            model.update { $0.append(annotation) }
            return annotation.id
        }
        let zero = CGRect(origin: start, size: .zero)

        switch model.tool {
        case .select:
            // Drag across marks to select them all.
            model.select(initial)
            drag = .marquee(start: p, current: p, initial: initial)
        case .text:
            let style = model.style(for: .text)
            let pad = TextMetrics.padding(style)
            let lineHeight = TextMetrics.textSize("", style).height
            beginTextEditing(at: CGPoint(x: p.x - pad.width, y: p.y - pad.height - lineHeight / 2), existing: nil)
        case .counter:
            let id = create(.counter(center: p, number: model.nextCounter))
            model.selectedID = id
            drag = moveDrag([id], from: p)
        case .pen:
            drag = .pen(id: create(.pen([p])))
        case .arrow:
            drag = .endpoint(id: create(.arrow(from: p, to: p)), movesStart: false, creating: true)
        case .line:
            drag = .endpoint(id: create(.line(from: p, to: p)), movesStart: false, creating: true)
        case .rectangle, .filledRectangle:
            drag = .rect(id: create(.rectangle(zero)), anchor: start, creating: true)
        case .ellipse:
            drag = .rect(id: create(.ellipse(zero)), anchor: start, creating: true)
        case .highlight:
            drag = .marker(id: create(.highlight([p])), start: p)
        case .redact:
            drag = .rect(id: create(.redact(zero)), anchor: start, creating: true)
        case .spotlight:
            drag = .rect(id: create(.spotlight(zero)), anchor: start, creating: true)
        }
    }

    private func moveDrag(_ ids: Set<UUID>, from p: CGPoint) -> Drag {
        let frames = model.annotations.filter { ids.contains($0.id) }.map(\.frame)
        let frame = frames.dropFirst().reduce(frames.first ?? .zero) { $0.union($1) }
        return .move(ids: ids, start: p, applied: .zero, frame: frame)
    }

    /// Nudges a move so the marks' edges or centre line up with another mark's or the image's,
    /// within a few screen points. Hold ⌘ to switch it for one drag, as with crop snapping.
    private func alignedMove(_ frame: CGRect, by delta: CGPoint, excluding ids: Set<UUID>, _ event: NSEvent) -> CGPoint {
        guides = ([], [])
        guard snaps(event) else { return delta }
        let others = [imageBounds] + model.annotations.filter { !ids.contains($0.id) }.map(\.frame)
        let reach = 5 / zoom
        func snap(_ moving: [CGFloat], _ targets: [CGFloat]) -> (shift: CGFloat, at: CGFloat)? {
            var best: (shift: CGFloat, at: CGFloat)?
            for value in moving {
                for target in targets where abs(target - value) <= reach && abs(target - value) < abs(best?.shift ?? .infinity) {
                    best = (target - value, target)
                }
            }
            return best
        }
        let moved = frame.offsetBy(dx: delta.x, dy: delta.y)
        var result = delta
        if let x = snap([moved.minX, moved.midX, moved.maxX], others.flatMap { [$0.minX, $0.midX, $0.maxX] }) {
            result.x += x.shift
            guides.xs = [x.at]
        }
        if let y = snap([moved.minY, moved.midY, moved.maxY], others.flatMap { [$0.minY, $0.midY, $0.maxY] }) {
            result.y += y.shift
            guides.ys = [y.at]
        }
        return result
    }

    override func mouseDragged(with event: NSEvent) {
        let raw = convert(event.locationInWindow, from: nil)
        let constrain = event.modifierFlags.contains(.shift)
        if case let .pan(start, origin) = drag, let clip = enclosingScrollView?.contentView {
            let moved = event.locationInWindow - start
            var rect = clip.bounds
            rect.origin = CGPoint(x: origin.x - moved.x / zoom, y: origin.y + moved.y / zoom)
            clip.setBoundsOrigin(clip.constrainBoundsRect(rect).origin)
            enclosingScrollView?.reflectScrolledClipView(clip)
            return
        }
        autoscroll(with: event)

        switch drag {
        case .none, .pan:
            break
        case let .move(ids, start, applied, frame):
            let delta = alignedMove(frame, by: raw - start, excluding: ids, event)
            model.translate(ids, by: delta - applied)
            drag = .move(ids: ids, start: start, applied: delta, frame: frame)
            marks.needsDisplay = true
        case let .marquee(start, _, initial):
            let box = CGRect(from: start, to: raw)
            let inside = model.annotations.filter { box.intersects($0.frame) }.map(\.id)
            model.select(initial + inside.filter { !initial.contains($0) })
            drag = .marquee(start: start, current: raw, initial: initial)
            marks.needsDisplay = true
        case let .textWidth(id):
            model.replace(id) { annotation in
                guard case .text = annotation.kind else { return annotation }
                var copy = annotation
                let pad = TextMetrics.padding(annotation.style)
                copy.wrapWidth = max(TextMetrics.minimumWrapWidth(annotation.style), raw.x - annotation.frame.minX - pad.width * 2)
                return copy
            }
        case let .rect(id, anchor, _):
            var p = raw
            if constrain {
                let side = max(abs(p.x - anchor.x), abs(p.y - anchor.y))
                p = CGPoint(
                    x: anchor.x + (p.x < anchor.x ? -side : side),
                    y: anchor.y + (p.y < anchor.y ? -side : side)
                )
            }
            model.replace(id) { $0.withRect(CGRect(from: anchor, to: p)) }
        case let .endpoint(id, movesStart, creating):
            model.replace(id) { annotation in
                guard let ends = annotation.endpoints else { return annotation }
                let fixed = movesStart ? ends.to : ends.from
                var p = raw
                if constrain {
                    // Snap to 45 degree steps.
                    let delta = raw - fixed
                    let step = CGFloat.pi / 4
                    let angle = (atan2(delta.y, delta.x) / step).rounded() * step
                    p = fixed + CGPoint(x: cos(angle), y: sin(angle)) * delta.length
                }
                let moved = annotation.withEndpoints(from: movesStart ? p : fixed, to: movesStart ? fixed : p)
                // A new curved arrow keeps its arc in proportion as it is drawn out.
                return creating && annotation.style.curved ? moved.withAutomaticBend() : moved
            }
        case let .bend(id):
            model.replace(id) { $0.bent(through: raw) }
        case let .pen(id):
            model.replace(id) { annotation in
                guard case var .pen(points) = annotation.kind,
                      let last = points.last, last.distance(to: raw) >= 1.5 / zoom else { return annotation }
                points.append(raw)
                var copy = annotation
                copy.kind = .pen(points)
                return copy
            }
        case let .marker(id, start):
            model.replace(id) { annotation in
                guard case var .highlight(points) = annotation.kind else { return annotation }
                if constrain {
                    // Shift draws it straight, level when it's nearly level.
                    points = [start, Self.leveled(from: start, to: raw)]
                } else {
                    guard let last = points.last, last.distance(to: raw) >= 1.5 / zoom else { return annotation }
                    points.append(raw)
                }
                var copy = annotation
                copy.kind = .highlight(points)
                return copy
            }
        case let .cropNew(anchor):
            let p = snapped(raw.clamped(to: imageBounds), event)
            model.crop?.rect = fitted(CGRect(from: anchor, to: p), anchor: anchor, toward: p)
        case let .cropMove(start, original):
            var rect = original.offsetBy(dx: raw.x - start.x, dy: raw.y - start.y)
            rect.origin.x = min(max(rect.minX, 0), imageBounds.width - rect.width)
            rect.origin.y = min(max(rect.minY, 0), imageBounds.height - rect.height)
            if snaps(event), let edges = edgeCandidates() {
                let reach = 8 / zoom
                let left = EdgeFinder.snap(rect.minX, to: edges.xs, reach: reach)
                let right = EdgeFinder.snap(rect.maxX, to: edges.xs, reach: reach)
                rect.origin.x += left != rect.minX ? left - rect.minX : right - rect.maxX
                let top = EdgeFinder.snap(rect.minY, to: edges.ys, reach: reach)
                let bottom = EdgeFinder.snap(rect.maxY, to: edges.ys, reach: reach)
                rect.origin.y += top != rect.minY ? top - rect.minY : bottom - rect.maxY
            }
            model.crop?.rect = rect
        case let .cropResize(handle, original):
            let p = snapped(raw.clamped(to: imageBounds), event)
            model.crop?.rect = resized(original, handle: handle, to: p)
        }
    }

    override func mouseUp(with event: NSEvent) {
        defer {
            drag = .none
            duplicatedFrom = nil
            guides = ([], [])
            marks.needsDisplay = true
            settleScroll()
        }
        switch drag {
        case .pan:
            window?.invalidateCursorRects(for: self)
            if let clip = superview { window?.invalidateCursorRects(for: clip) }
        case let .move(ids, _, applied, _) where ids.first == duplicatedFrom?.copy && applied == .zero:
            // An option-click that never moved: no copy stacked invisibly on the original.
            let original = duplicatedFrom?.original
            model.discardGesture()
            model.selectedID = original
        case let .rect(id, _, creating) where creating:
            finishCreating(id) { $0.frame.width >= 4 || $0.frame.height >= 4 }
        case let .endpoint(id, _, creating) where creating:
            finishCreating(id) { annotation in
                annotation.endpoints.map { $0.from.distance(to: $0.to) >= 6 } ?? false
            }
        case let .pen(id):
            guard case let .pen(points)? = model.annotations.first(where: { $0.id == id })?.kind else { break }
            if points.count < 2 {
                model.discardGesture()
                model.selectedID = clickedAreaMark
            } else if Settings.shared.recognizesShapes, let shape = ShapeRecognizer.recognize(points) {
                // A separate undo step, so ⌘Z brings the sketch back.
                model.beginGesture()
                model.replace(id) { var copy = $0; copy.kind = shape.kind; return copy }
                model.showToast("Made it a \(shape.name). ⌘Z keeps the sketch")
            }
        case let .marker(id, _):
            guard let annotation = model.annotations.first(where: { $0.id == id }),
                  case let .highlight(points) = annotation.kind else { break }
            let length = zip(points, points.dropFirst()).reduce(0) { $0 + $1.0.distance(to: $1.1) }
            if points.count < 2 || length < 3 {
                model.discardGesture()
                model.selectedID = clickedAreaMark
            } else if let tidy = Self.tidied(points, width: annotation.style.size) {
                model.replace(id) { var copy = $0; copy.kind = .highlight(tidy); return copy }
            }
        case .cropNew:
            // A click outside the box, not a drag, leaves the old box alone rather than a sliver.
            if let rect = model.crop?.rect, rect.width < 4 || rect.height < 4 {
                model.crop?.rect = imageBounds
            }
        default:
            break
        }
    }

    /// The end of a straight marker stroke, pulled level when it's within a few degrees of it.
    private static func leveled(from start: CGPoint, to end: CGPoint) -> CGPoint {
        let delta = end - start
        guard abs(delta.x) > 0, abs(delta.y) / abs(delta.x) < tan(8 * CGFloat.pi / 180) else { return end }
        return CGPoint(x: end.x, y: start.y)
    }

    /// A hand-drawn marker stroke that stayed close to a straight line becomes that line, and one
    /// that ran nearly level becomes level, centred on the stroke: a tidy band across the text.
    /// Nil leaves the stroke as drawn.
    private static func tidied(_ points: [CGPoint], width: CGFloat) -> [CGPoint]? {
        guard points.count > 2, let first = points.first, let last = points.last else { return nil }
        let chord = last - first
        guard chord.length > width else { return nil }
        let tolerance = max(width * 0.45, 3)
        guard points.allSatisfy({ $0.distance(toSegment: first, last) <= tolerance }) else { return nil }
        if abs(chord.y) / max(abs(chord.x), 0.001) < tan(8 * CGFloat.pi / 180) {
            let y = points.reduce(0) { $0 + $1.y } / CGFloat(points.count)
            return [CGPoint(x: first.x, y: y), CGPoint(x: last.x, y: y)]
        }
        return [first, last]
    }

    private func finishCreating(_ id: UUID, isValid: (Annotation) -> Bool) {
        guard let annotation = model.annotations.first(where: { $0.id == id }) else { return }
        if isValid(annotation) {
            model.selectedID = id
        } else {
            model.discardGesture()
            model.selectedID = clickedAreaMark
        }
    }

    // MARK: Crop geometry

    /// Snapping is on when the setting says so, and ⌘ flips it for the length of a drag.
    private func snaps(_ event: NSEvent) -> Bool {
        model.snapsToEdges != event.modifierFlags.contains(.command)
    }

    private func edgeCandidates() -> (xs: [CGFloat], ys: [CGFloat])? {
        let id = ObjectIdentifier(model.base)
        if edges?.base != id {
            let found = EdgeFinder.edges(in: model.base, scale: model.scale)
            edges = (id, found.xs + [0, model.size.width], found.ys + [0, model.size.height])
        }
        return edges.map { ($0.xs, $0.ys) }
    }

    private func snapped(_ p: CGPoint, _ event: NSEvent) -> CGPoint {
        guard snaps(event), let edges = edgeCandidates() else { return p }
        let reach = 8 / zoom
        return CGPoint(x: EdgeFinder.snap(p.x, to: edges.xs, reach: reach), y: EdgeFinder.snap(p.y, to: edges.ys, reach: reach))
    }

    private var cropRatio: CGFloat? { model.crop?.aspect.value(original: model.size) }

    /// A box from `anchor` toward `p`, held to the crop's shape and kept inside the image.
    private func fitted(_ rect: CGRect, anchor: CGPoint, toward p: CGPoint) -> CGRect {
        guard let ratio = cropRatio else { return rect.intersection(imageBounds) }
        let dx: CGFloat = p.x < anchor.x ? -1 : 1, dy: CGFloat = p.y < anchor.y ? -1 : 1
        let roomX = dx > 0 ? imageBounds.maxX - anchor.x : anchor.x
        let roomY = dy > 0 ? imageBounds.maxY - anchor.y : anchor.y
        var width = max(abs(p.x - anchor.x), abs(p.y - anchor.y) * ratio)
        width = min(width, roomX, roomY * ratio)
        let height = width / ratio
        return CGRect(from: anchor, to: CGPoint(x: anchor.x + dx * width, y: anchor.y + dy * height))
    }

    private func resized(_ original: CGRect, handle: CropHandle, to p: CGPoint) -> CGRect {
        var minX = original.minX, maxX = original.maxX, minY = original.minY, maxY = original.maxY
        if handle.x < 0 { minX = p.x } else if handle.x > 0 { maxX = p.x }
        if handle.y < 0 { minY = p.y } else if handle.y > 0 { maxY = p.y }
        let free = CGRect(x: min(minX, maxX), y: min(minY, maxY), width: max(abs(maxX - minX), 1), height: max(abs(maxY - minY), 1))
        guard let ratio = cropRatio else { return free.intersection(imageBounds) }

        if handle.x != 0, handle.y != 0 {
            // A corner: the opposite corner stays put.
            let anchor = CGPoint(x: handle.x < 0 ? original.maxX : original.minX, y: handle.y < 0 ? original.maxY : original.minY)
            return fitted(free, anchor: anchor, toward: p)
        }
        // An edge: the other side grows about the box's centre line.
        var rect = free
        if handle.x != 0 {
            rect.size.height = rect.width / ratio
            rect.origin.y = original.midY - rect.height / 2
        } else {
            rect.size.width = rect.height * ratio
            rect.origin.x = original.midX - rect.width / 2
        }
        if !imageBounds.contains(rect) {
            let clipped = rect.intersection(imageBounds)
            let scale = min(clipped.width / rect.width, clipped.height / rect.height)
            let size = CGSize(width: rect.width * scale, height: rect.height * scale)
            rect = CGRect(
                x: handle.x < 0 ? rect.maxX - size.width : handle.x > 0 ? rect.minX : original.midX - size.width / 2,
                y: handle.y < 0 ? rect.maxY - size.height : handle.y > 0 ? rect.minY : original.midY - size.height / 2,
                width: size.width, height: size.height
            )
            rect.origin.x = min(max(rect.minX, 0), imageBounds.width - rect.width)
            rect.origin.y = min(max(rect.minY, 0), imageBounds.height - rect.height)
        }
        return rect
    }

    // MARK: Keyboard

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard modifiers.isDisjoint(with: [.command, .control, .option]) else {
            super.keyDown(with: event)
            return
        }
        if model.crop != nil {
            switch event.keyCode {
            case 53: model.cancelCrop()
            case 36, 76: model.applyCrop()
            default: super.keyDown(with: event)
            }
            return
        }
        switch event.keyCode {
        case 51, 117:
            model.deleteSelected()
        case 53:
            if model.selectedID == nil {
                onEscape?()
                return
            }
            model.selectedID = nil
            marks.needsDisplay = true
        case 36, 76:
            onDone?()
        case 49:
            // Space: the hand, for dragging the view around.
            if !event.isARepeat { NSCursor.openHand.set() }
        case 123 ... 126:
            guard model.selectedID != nil else { return }
            let step: CGFloat = modifiers.contains(.shift) ? 10 : 1
            let delta: CGPoint = switch event.keyCode {
            case 123: CGPoint(x: -step, y: 0)
            case 124: CGPoint(x: step, y: 0)
            case 125: CGPoint(x: 0, y: step)
            default: CGPoint(x: 0, y: -step)
            }
            model.nudgeSelection(by: delta)
        default:
            guard let character = event.charactersIgnoringModifiers?.lowercased().first else { return }
            if character == "[" || character == "]" {
                model.stepSize(up: character == "]")
            } else if character == "c" {
                model.beginCrop()
            } else if let tool = Tool.allCases.first(where: { $0.key == character }) {
                model.setTool(tool)
            } else if let digit = character.wholeNumberValue {
                model.setColor(Ink.palette[(digit + 9) % 10])
            } else {
                super.keyDown(with: event)
            }
        }
    }

    // MARK: Edit menu

    // Undo lives here rather than on the window controller because NSWindow answers undo: itself,
    // and would swallow it before the controller saw it.
    @objc func undo(_ sender: Any?) {
        if let textEditor { textEditor.undoManager?.undo() } else { model.undo() }
    }

    @objc func redo(_ sender: Any?) {
        if let textEditor { textEditor.undoManager?.redo() } else { model.redo() }
    }

    override func keyUp(with event: NSEvent) {
        guard event.keyCode == 49 else { return super.keyUp(with: event) }
        window?.invalidateCursorRects(for: self)
        if let clip = superview { window?.invalidateCursorRects(for: clip) }
        cursor.set()
    }

    @objc func delete(_ sender: Any?) { model.deleteSelected() }

    override func selectAll(_ sender: Any?) {
        model.selectAll()
        marks.needsDisplay = true
    }

    // MARK: Copying marks

    /// Marks on the clipboard, alongside the image, so they can be pasted into this editor or another.
    static let marksType = NSPasteboard.PasteboardType("app.shotput.marks")

    /// Adds the selected marks to what's on the clipboard. Called after ⌘C has put the image there.
    func addSelectedMarks(to pasteboard: NSPasteboard) {
        let marks = model.selectedMarks
        guard !marks.isEmpty, let data = try? JSONEncoder().encode(marks) else { return }
        pasteboard.addTypes([Self.marksType], owner: nil)
        pasteboard.setData(data, forType: Self.marksType)
    }

    @objc func cut(_ sender: Any?) {
        let marks = model.selectedMarks
        guard !marks.isEmpty, let data = try? JSONEncoder().encode(marks) else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setData(data, forType: Self.marksType)
        model.deleteSelected()
    }

    @objc func paste(_ sender: Any?) {
        guard let data = NSPasteboard.general.data(forType: Self.marksType),
              let marks = try? JSONDecoder().decode([Annotation].self, from: data) else { return }
        model.setTool(.select)
        model.paste(marks)
        marks.isEmpty ? () : model.showToast(marks.count == 1 ? L("Pasted 1 mark") : String(format: L("Pasted %d marks"), marks.count))
    }

    // MARK: Arrange

    @objc func bringForward(_ sender: Any?) { model.arrange(.forward) }
    @objc func sendBackward(_ sender: Any?) { model.arrange(.backward) }
    @objc func bringToFront(_ sender: Any?) { model.arrange(.front) }
    @objc func sendToBack(_ sender: Any?) { model.arrange(.back) }

    /// The Arrange menu's align items, told apart by tag: left, centre, right, top, middle, bottom.
    @objc func alignMarks(_ sender: NSMenuItem) {
        let all: [EditorModel.Alignment] = [.left, .centerX, .right, .top, .centerY, .bottom]
        guard all.indices.contains(sender.tag) else { return }
        model.align(all[sender.tag])
    }

    @objc func distributeHorizontally(_ sender: Any?) { model.distribute(horizontally: true) }
    @objc func distributeVertically(_ sender: Any?) { model.distribute(horizontally: false) }

    @objc func duplicate(_ sender: Any?) {
        model.duplicateSelected()
        marks.needsDisplay = true
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(undo(_:)): textEditor?.undoManager?.canUndo ?? model.canUndo
        case #selector(redo(_:)): textEditor?.undoManager?.canRedo ?? model.canRedo
        case #selector(delete(_:)), #selector(duplicate(_:)), #selector(cut(_:)),
             #selector(bringForward(_:)), #selector(sendBackward(_:)), #selector(bringToFront(_:)), #selector(sendToBack(_:)),
             #selector(alignMarks(_:)):
            model.selectedID != nil && model.crop == nil
        case #selector(distributeHorizontally(_:)), #selector(distributeVertically(_:)): model.selectedIDs.count >= 3
        case #selector(selectAll(_:)): !model.annotations.isEmpty && model.crop == nil
        case #selector(paste(_:)): NSPasteboard.general.availableType(from: [Self.marksType]) != nil
        default: true
        }
    }

    // MARK: Text editing

    private func beginTextEditing(at origin: CGPoint, existing: Annotation?) {
        let style = existing?.style ?? model.style(for: .text)
        // New text wraps at the image's right edge rather than running off it. Text started
        // outside the image, or too close to the edge to fit a word, runs free.
        var wrap = existing?.wrapWidth
        var autoWrap = false
        if existing == nil, imageBounds.contains(origin) {
            let room = imageBounds.maxX - origin.x - TextMetrics.padding(style).width * 2 - 3
            if room >= style.size * 4 {
                wrap = room
                autoWrap = true
            }
        }
        editing = (existing?.id, origin, style, wrap, autoWrap)
        let pill = style.text == .pill

        let editor = NSTextView(frame: .zero)
        textUndo = UndoManager()
        editor.delegate = self
        editor.isRichText = false
        editor.alignment = style.alignment.ns
        editor.allowsUndo = true
        editor.font = TextMetrics.font(style)
        editor.textColor = pill ? style.color.onInk : style.color.nsColor
        editor.insertionPointColor = pill ? style.color.onInk : style.color.nsColor
        editor.drawsBackground = false
        editor.textContainerInset = TextMetrics.padding(style)
        editor.textContainer?.lineFragmentPadding = 0
        editor.textContainer?.widthTracksTextView = false
        editor.textContainer?.containerSize = CGSize(width: wrap.map { max($0, TextMetrics.minimumWrapWidth(style)) } ?? 10_000, height: 10_000)
        editor.isVerticallyResizable = false
        editor.isHorizontallyResizable = false
        editor.wantsLayer = true
        editor.layer?.backgroundColor = pill ? style.color.cgColor : NSColor.clear.cgColor
        editor.layer?.cornerRadius = pill ? min(style.size * 0.45, 100) : 0
        editor.focusRingType = .none
        if case let .text(_, string)? = existing?.kind { editor.string = string }

        textEditor = editor
        addSubview(editor)
        sizeEditorToFit()
        window?.makeFirstResponder(editor)
        editor.selectAll(nil)
        marks.needsDisplay = true
    }

    private func sizeEditorToFit() {
        guard let textEditor, let editing else { return }
        var frame = TextMetrics.frame(origin: editing.origin, string: textEditor.string, style: editing.style, wrap: editing.wrap)
        frame.size.width += 3 // room for the caret
        textEditor.frame = frame
    }

    func textDidChange(_ notification: Notification) { sizeEditorToFit() }

    func undoManager(for view: NSTextView) -> UndoManager? { textUndo }

    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
                textView.insertNewlineIgnoringFieldEditor(nil)
            } else {
                commitText()
            }
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            commitText()
            return true
        default:
            return false
        }
    }

    func textDidEndEditing(_ notification: Notification) { commitText() }

    func commitText() {
        guard let editor = textEditor, let editing else { return }
        textEditor = nil
        self.editing = nil
        let string = editor.string.trimmingCharacters(in: .whitespacesAndNewlines)
        textUndo?.removeAllActions()
        textUndo = nil
        editor.delegate = nil
        editor.removeFromSuperview()

        if let id = editing.id {
            model.beginGesture()
            if string.isEmpty {
                model.update { $0.removeAll { $0.id == id } }
                model.selectedID = nil
            } else {
                model.replace(id) { var copy = $0; copy.kind = .text(origin: editing.origin, string: string); return copy }
            }
        } else if !string.isEmpty {
            // Wrapped only to stay on the image: no width to keep if it never got that long.
            let wraps = editing.wrap.map { !editing.autoWrap || TextMetrics.textSize(string, editing.style).width > $0 } ?? false
            let annotation = Annotation(
                kind: .text(origin: editing.origin, string: string), style: editing.style, wrapWidth: wraps ? editing.wrap : nil
            )
            model.perform { $0.append(annotation) }
            model.selectedID = annotation.id
        }
        marks.needsDisplay = true
        if window?.firstResponder !== self { window?.makeFirstResponder(self) }
    }
}

/// Transparent drawing surface for marks. Mouse events fall through to the canvas.
private final class MarkView: NSView {
    var draw: ((CGContext) -> Void)?

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        draw?(ctx)
    }
}
