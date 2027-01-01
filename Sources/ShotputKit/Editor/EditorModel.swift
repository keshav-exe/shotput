import AppKit
import Combine

/// The editor's document: a base image, the marks on it, and the current drawing style.
final class EditorModel: ObservableObject {
    private struct Snapshot {
        let base: CGImage
        let annotations: [Annotation]
        let backdrop: AppliedBackdrop?
        let geometry: CGAffineTransform
    }

    /// The image as it was before a backdrop was added, and the backdrop around it now.
    struct AppliedBackdrop {
        let plain: CGImage
        let style: Backdrop.Style
    }

    /// Base image pixels per point.
    let scale: CGFloat

    @Published private(set) var base: CGImage
    @Published private(set) var annotations: [Annotation] = []
    /// The selected mark: the one the style controls show and the handles belong to.
    @Published var selectedID: UUID? {
        didSet {
            if !keepsOtherSelection { otherSelection = [] }
            adoptSelectionStyle()
        }
    }
    /// Marks selected alongside `selectedID`, by shift-click, a selection box, or Select All.
    /// Setting `selectedID` on its own selects just that one mark.
    @Published private(set) var otherSelection: Set<UUID> = []
    private var keepsOtherSelection = false
    /// Custom colours used lately, newest first, for the colour popover.
    @Published private(set) var recentColors: [Ink] = []
    private var recentColorKey: String?
    @Published private(set) var tool: Tool
    /// The style the toolbar shows: the selected mark's, or else the current tool's.
    @Published private(set) var style: MarkStyle
    @Published private(set) var canUndo = false
    @Published private(set) var canRedo = false
    @Published private(set) var toast: String?
    @Published private(set) var backdrop: AppliedBackdrop?
    /// Non-nil while the crop mode is open.
    @Published var crop: CropState?
    @Published var snapsToEdges: Bool {
        didSet { defaults.set(snapsToEdges, forKey: "editor.snapsToEdges") }
    }

    private var undoStack: [Snapshot] = []
    private var redoStack: [Snapshot] = []
    private var gesturePending = false
    private var gestureCheckpointed = false
    /// Consecutive changes with the same key, like dragging through the colour picker or holding
    /// an arrow key, share one undo step.
    private var coalesceKey: String?
    private var styles: [Tool: MarkStyle]
    private var toastDismissal: DispatchWorkItem?
    private let defaults = UserDefaults.standard

    /// The image as the editor opened it, for Revert to Original.
    private let original: (base: CGImage, backdrop: AppliedBackdrop?)
    private var originalBackdrop: AppliedBackdrop?
    /// Maps points on the original image to points on the current one, through every crop,
    /// turn, flip, resize, and backdrop since.
    private(set) var geometry = CGAffineTransform.identity

    init(base: CGImage, scale: CGFloat) {
        self.base = base
        self.scale = scale
        original = (base, nil)
        let tool = Tool(rawValue: defaults.string(forKey: "editor.toolName") ?? "") ?? .arrow
        self.tool = tool
        var styles: [Tool: MarkStyle] = [:]
        if let data = defaults.data(forKey: "editor.styles"),
           let saved = try? JSONDecoder().decode([String: MarkStyle].self, from: data) {
            for (name, style) in saved { if let tool = Tool(rawValue: name) { styles[tool] = style } }
        }
        // Earlier versions could leave the rectangle tool holding a solid fill, and the other way round.
        if styles[.rectangle]?.fill == .solid { styles[.rectangle]?.fill = .outline }
        styles[.filledRectangle]?.fill = .solid
        self.styles = styles
        style = styles[tool] ?? .defaults(for: tool)
        snapsToEdges = defaults.object(forKey: "editor.snapsToEdges") as? Bool ?? true
        if let data = defaults.data(forKey: "editor.recentColors"), let saved = try? JSONDecoder().decode([Ink].self, from: data) {
            recentColors = saved
        }
        harmonizeSharedSettings()
    }

    /// Image size in points.
    var size: CGSize { CGSize(width: CGFloat(base.width) / scale, height: CGFloat(base.height) / scale) }
    var pixelSize: CGSize { CGSize(width: base.width, height: base.height) }
    var selected: Annotation? { annotations.first { $0.id == selectedID } }
    /// Every selected mark's id, the main one included.
    var selectedIDs: Set<UUID> {
        guard let selectedID else { return [] }
        let live = Set(annotations.map(\.id))
        return otherSelection.union([selectedID]).intersection(live)
    }
    /// The selected marks, bottom to top.
    var selectedMarks: [Annotation] {
        let ids = selectedIDs
        return annotations.filter { ids.contains($0.id) }
    }
    var imageBounds: CGRect { CGRect(origin: .zero, size: size) }
    /// The image plus any marks drawn past its edge: what copying or saving produces.
    var canvas: CGRect { Annotation.canvas(image: imageBounds, annotations: annotations) }
    /// The tool whose style controls apply right now.
    var styleTool: Tool { selected?.tool ?? tool }
    var isEdited: Bool { canUndo }
    /// Whether anything has changed the image's shape or pixels since the editor opened.
    var canRevert: Bool { base !== original.base || !geometry.isIdentity }

    var nextCounter: Int {
        let numbers = annotations.compactMap { annotation -> Int? in
            if case let .counter(_, number) = annotation.kind { return number }
            return nil
        }
        return (numbers.max() ?? 0) + 1
    }

    func style(for tool: Tool) -> MarkStyle { styles[tool] ?? .defaults(for: tool) }

    func make(_ kind: Annotation.Kind) -> Annotation {
        Annotation(kind: kind, style: style(for: tool))
    }

    /// Cover secrets found by OCR. One undo step, even when several boxes land.
    func addRedactions(_ marks: [Annotation]) {
        guard !marks.isEmpty else { return }
        perform { $0.append(contentsOf: marks) }
        select(marks.map(\.id))
    }

    /// Drops or pastes pictures as marks. `rects` matches `pictures`.
    func addImages(_ pictures: [MarkImage], rects: [CGRect]) {
        guard !pictures.isEmpty, pictures.count == rects.count else { return }
        let style = style(for: .image)
        let marks = zip(pictures, rects).map { Annotation(kind: .image($0.1, $0.0), style: style) }
        perform { $0.append(contentsOf: marks) }
        setTool(.select)
        select(marks.map(\.id))
    }

    // MARK: Editing with undo

    /// Call at the start of a mouse gesture. The first `update` after it records one undo step,
    /// however many updates the drag goes on to make.
    func beginGesture() {
        gesturePending = true
        gestureCheckpointed = false
        coalesceKey = nil
    }

    func update(_ body: (inout [Annotation]) -> Void) {
        if gesturePending {
            checkpoint()
            gesturePending = false
            gestureCheckpointed = true
        }
        body(&annotations)
    }

    func perform(_ body: (inout [Annotation]) -> Void) {
        beginGesture()
        update(body)
    }

    func replace(_ id: UUID, _ transform: (Annotation) -> Annotation) {
        update { list in
            guard let index = list.firstIndex(where: { $0.id == id }) else { return }
            list[index] = transform(list[index])
        }
    }

    /// Rolls back a gesture that turned out to be a no-op, such as a click with a shape tool.
    func discardGesture() {
        gesturePending = false
        guard gestureCheckpointed, let snapshot = undoStack.popLast() else { return }
        gestureCheckpointed = false
        annotations = snapshot.annotations
        canUndo = !undoStack.isEmpty
    }

    private func checkpoint() {
        undoStack.append(snapshot())
        redoStack.removeAll()
        canUndo = true
        canRedo = false
    }

    private func snapshot() -> Snapshot {
        Snapshot(base: base, annotations: annotations, backdrop: backdrop, geometry: geometry)
    }

    func undo() {
        guard let snapshot = undoStack.popLast() else { return }
        redoStack.append(self.snapshot())
        restore(snapshot)
    }

    func redo() {
        guard let snapshot = redoStack.popLast() else { return }
        undoStack.append(self.snapshot())
        restore(snapshot)
    }

    private func restore(_ snapshot: Snapshot) {
        coalesceKey = nil
        base = snapshot.base
        annotations = snapshot.annotations
        backdrop = snapshot.backdrop
        geometry = snapshot.geometry
        selectedID = nil
        canUndo = !undoStack.isEmpty
        canRedo = !redoStack.isEmpty
        if crop != nil { crop?.rect = CGRect(origin: .zero, size: size) }
    }

    /// Moves the selected marks by a few points. A run of nudges undoes as one step, so holding
    /// an arrow key doesn't fill the undo history.
    func nudgeSelection(by delta: CGPoint) {
        let ids = selectedIDs
        guard !ids.isEmpty else { return }
        let key = "nudge-" + ids.map(\.uuidString).sorted().joined()
        if coalesceKey != key { beginGesture() }
        translate(ids, by: delta)
        coalesceKey = key
    }

    /// Moves marks within the current gesture.
    func translate(_ ids: Set<UUID>, by delta: CGPoint) {
        guard delta != .zero else { return }
        update { list in
            for index in list.indices where ids.contains(list[index].id) { list[index] = list[index].translated(by: delta) }
        }
    }

    /// Copies a mark into the current gesture and returns the copy's id. A step number takes the
    /// next number rather than repeating its own.
    func duplicate(_ id: UUID, offset: CGPoint) -> UUID? {
        guard let original = annotations.first(where: { $0.id == id }) else { return nil }
        let copy = fresh(original, offset: offset)
        update { $0.append(copy) }
        return copy.id
    }

    /// A copy of a mark with an id of its own, moved by `offset`.
    private func fresh(_ original: Annotation, offset: CGPoint, counter: Int? = nil) -> Annotation {
        var kind = original.kind
        if case let .counter(center, _) = kind { kind = .counter(center: center, number: counter ?? nextCounter) }
        var copy = Annotation(kind: kind, style: original.style, bend: original.bend, wrapWidth: original.wrapWidth)
        copy.clippedToImage = original.clippedToImage
        return copy.translated(by: offset)
    }

    /// ⌘D: copies of the selected marks, a little down and to the right, selected.
    func duplicateSelected() {
        let marks = selectedMarks
        guard !marks.isEmpty else { return }
        add(marks, offset: CGPoint(x: 12, y: 12))
    }

    /// Adds copies of marks, from ⌘D or the clipboard, as one undo step, and selects them.
    func add(_ marks: [Annotation], offset: CGPoint) {
        guard !marks.isEmpty else { return }
        beginGesture()
        var counter = nextCounter
        let copies = marks.map { mark -> Annotation in
            defer { if case .counter = mark.kind { counter += 1 } }
            return fresh(mark, offset: offset, counter: counter)
        }
        update { $0.append(contentsOf: copies) }
        select(copies.map(\.id))
    }

    /// Pastes marks copied from this editor or another. Pasting where the same marks already
    /// sit steps each paste down and to the right, so the copy never hides under the original.
    func paste(_ marks: [Annotation]) {
        guard !marks.isEmpty else { return }
        var offset = CGPoint.zero
        func covered(_ offset: CGPoint) -> Bool {
            marks.contains { mark in annotations.contains { $0.kind == mark.translated(by: offset).kind } }
        }
        while covered(offset), offset.x < 600 { offset = offset + CGPoint(x: 12, y: 12) }
        add(marks, offset: offset)
    }

    // MARK: Selecting several

    /// Selects these marks, the last as the main one.
    func select(_ ids: [UUID]) {
        keepsOtherSelection = true
        selectedID = ids.last
        otherSelection = Set(ids.dropLast())
        keepsOtherSelection = false
    }

    /// Shift-click: adds a mark to the selection, or takes it out.
    func toggleSelection(_ id: UUID) {
        var ids = selectedMarks.map(\.id)
        if let index = ids.firstIndex(of: id) { ids.remove(at: index) } else { ids.append(id) }
        select(ids)
    }

    func selectAll() { select(annotations.map(\.id)) }

    // MARK: Arranging

    enum Arrangement { case forward, backward, front, back }

    /// Moves the selected marks up or down the stack.
    func arrange(_ arrangement: Arrangement) {
        let ids = selectedIDs
        guard !ids.isEmpty else { return }
        var list = annotations
        switch arrangement {
        case .front:
            list = list.filter { !ids.contains($0.id) } + list.filter { ids.contains($0.id) }
        case .back:
            list = list.filter { ids.contains($0.id) } + list.filter { !ids.contains($0.id) }
        case .forward:
            for index in stride(from: list.count - 2, through: 0, by: -1)
                where ids.contains(list[index].id) && !ids.contains(list[index + 1].id) {
                list.swapAt(index, index + 1)
            }
        case .backward:
            for index in 1 ..< max(list.count, 1)
                where ids.contains(list[index].id) && !ids.contains(list[index - 1].id) {
                list.swapAt(index, index - 1)
            }
        }
        guard list.map(\.id) != annotations.map(\.id) else { return }
        perform { $0 = list }
    }

    enum Alignment { case left, centerX, right, top, centerY, bottom }

    /// Lines the selected marks up with each other, or one mark with the image.
    func align(_ alignment: Alignment) {
        let marks = selectedMarks
        guard let first = marks.first else { return }
        let target = marks.count == 1 ? imageBounds : marks.dropFirst().reduce(first.frame) { $0.union($1.frame) }
        beginGesture()
        update { list in
            for index in list.indices where marks.contains(where: { $0.id == list[index].id }) {
                let frame = list[index].frame
                let delta: CGPoint = switch alignment {
                case .left: CGPoint(x: target.minX - frame.minX, y: 0)
                case .centerX: CGPoint(x: target.midX - frame.midX, y: 0)
                case .right: CGPoint(x: target.maxX - frame.maxX, y: 0)
                case .top: CGPoint(x: 0, y: target.minY - frame.minY)
                case .centerY: CGPoint(x: 0, y: target.midY - frame.midY)
                case .bottom: CGPoint(x: 0, y: target.maxY - frame.maxY)
                }
                list[index] = list[index].translated(by: delta)
            }
        }
    }

    /// Spaces three or more selected marks evenly between the outermost two.
    func distribute(horizontally: Bool) {
        let marks = selectedMarks.sorted { horizontally ? $0.frame.midX < $1.frame.midX : $0.frame.midY < $1.frame.midY }
        guard marks.count >= 3, let first = marks.first, let last = marks.last else { return }
        func start(_ r: CGRect) -> CGFloat { horizontally ? r.minX : r.minY }
        func length(_ r: CGRect) -> CGFloat { horizontally ? r.width : r.height }
        let span = start(last.frame) + length(last.frame) - start(first.frame)
        let gap = (span - marks.reduce(0) { $0 + length($1.frame) }) / CGFloat(marks.count - 1)
        var position = start(first.frame)
        var moves: [UUID: CGPoint] = [:]
        for mark in marks {
            let shift = position - start(mark.frame)
            moves[mark.id] = horizontally ? CGPoint(x: shift, y: 0) : CGPoint(x: 0, y: shift)
            position += length(mark.frame) + gap
        }
        beginGesture()
        update { list in
            for index in list.indices { if let move = moves[list[index].id] { list[index] = list[index].translated(by: move) } }
        }
    }

    func deleteSelected() {
        let ids = selectedIDs
        guard !ids.isEmpty else { return }
        selectedID = nil
        perform { $0.removeAll { ids.contains($0.id) } }
    }

    // MARK: Image geometry

    /// Swaps the base image for one reshaped by `transform`, as one undo step, carrying the marks along.
    private func reshape(to image: CGImage, by transform: CGAffineTransform, keepsBackdrop: Bool = false) {
        beginGesture()
        update { list in list = list.map { $0.applying(transform) } }
        base = image
        geometry = geometry.concatenating(transform)
        // The new pixels own the backdrop now, so there is nothing left to swap.
        if !keepsBackdrop { backdrop = nil }
        selectedID = nil
    }

    func crop(to rect: CGRect) {
        let pixels = CGRect(
            x: rect.minX * scale, y: rect.minY * scale, width: rect.width * scale, height: rect.height * scale
        ).integral
        guard let cropped = base.cropping(to: pixels) else { return }
        reshape(to: cropped, by: CGAffineTransform(translationX: -pixels.minX / scale, y: -pixels.minY / scale))
        // A crop is the frame the person chose: marks it cut through stay cut, rather than
        // growing the canvas straight back out.
        let bounds = imageBounds
        update { list in
            for index in list.indices where list[index].reachesPast(bounds) { list[index].clippedToImage = true }
        }
    }

    func rotate(clockwise: Bool) {
        let old = size
        guard let turned = ImageOps.rotated(base, clockwise: clockwise) else { return }
        let t = clockwise
            ? CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: old.height, ty: 0)
            : CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: old.width)
        reshape(to: turned, by: t)
        if let box = crop?.rect { crop?.rect = box.applying(t).standardized }
    }

    func flip(horizontally: Bool) {
        let old = size
        guard let flipped = ImageOps.flipped(base, horizontally: horizontally) else { return }
        let t = horizontally
            ? CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: old.width, ty: 0)
            : CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: old.height)
        reshape(to: flipped, by: t)
        if let box = crop?.rect { crop?.rect = box.applying(t).standardized }
    }

    /// Scales the image to a new pixel size. Marks scale with it, so the result looks the same, smaller.
    func resample(toPixels target: CGSize) {
        let width = Int(target.width.rounded()), height = Int(target.height.rounded())
        guard width > 0, height > 0, width != base.width || height != base.height,
              let image = ImageOps.resampled(base, width: width, height: height) else { return }
        let t = CGAffineTransform(scaleX: CGFloat(width) / CGFloat(base.width), y: CGFloat(height) / CGFloat(base.height))
        reshape(to: image, by: t)
    }

    /// Back to the image as the editor opened it, with every mark put back where it was drawn.
    func revertToOriginal() {
        guard canRevert else { return }
        let back = geometry.inverted()
        beginGesture()
        update { list in list = list.map { $0.applying(back) } }
        base = original.base
        backdrop = originalBackdrop
        geometry = .identity
        selectedID = nil
        if crop != nil { crop?.rect = CGRect(origin: .zero, size: size) }
    }

    // MARK: Crop mode

    func beginCrop() {
        guard crop == nil else { return }
        selectedID = nil
        crop = CropState(rect: CGRect(origin: .zero, size: size))
    }

    func cancelCrop() { crop = nil }

    /// Crops to the box, scales the result if a smaller size was picked, and closes the crop mode.
    func applyCrop() {
        guard let state = crop else { return }
        crop = nil
        let box = state.rect.intersection(CGRect(origin: .zero, size: size))
        let whole = box.integral == CGRect(origin: .zero, size: size).integral
        if box.width >= 1, box.height >= 1, !whole { crop(to: box) }
        if state.outputScale < 0.999 {
            resample(toPixels: CGSize(width: CGFloat(base.width) * state.outputScale, height: CGFloat(base.height) * state.outputScale))
        }
    }

    /// Holds the crop box to a shape, keeping its centre and fitting it inside the image.
    func setCropAspect(_ aspect: AspectRatio) {
        guard var state = crop else { return }
        state.aspect = aspect
        if let ratio = aspect.value(original: size) {
            let bounds = CGRect(origin: .zero, size: size)
            var width = state.rect.width, height = width / ratio
            if height > state.rect.height { height = state.rect.height; width = height * ratio }
            // Use as much of the image as the shape allows when the box is small.
            if width < bounds.width * 0.5, height < bounds.height * 0.5 {
                width = bounds.width; height = width / ratio
                if height > bounds.height { height = bounds.height; width = height * ratio }
            }
            var rect = CGRect(x: state.rect.midX - width / 2, y: state.rect.midY - height / 2, width: width, height: height)
            rect.origin.x = min(max(rect.minX, 0), bounds.width - width)
            rect.origin.y = min(max(rect.minY, 0), bounds.height - height)
            state.rect = rect
        }
        crop = state
    }

    /// Sets the crop box's size in pixels, keeping its top-left corner where it can.
    func setCropPixelSize(width: CGFloat?, height: CGFloat?) {
        guard var state = crop else { return }
        let bounds = CGRect(origin: .zero, size: size)
        var w = (width ?? state.rect.width * scale) / scale
        var h = (height ?? state.rect.height * scale) / scale
        if let ratio = state.aspect.value(original: size) {
            if width != nil { h = w / ratio } else { w = h * ratio }
        }
        w = min(max(w, 1), bounds.width)
        h = min(max(h, 1), bounds.height)
        state.rect = CGRect(
            x: min(state.rect.minX, bounds.width - w), y: min(state.rect.minY, bounds.height - h), width: w, height: h
        )
        crop = state
    }

    // MARK: Backdrop

    /// Starts the editor on an image that was framed as it was captured.
    func adoptBackdrop(plain: CGImage, style: Backdrop.Style) {
        backdrop = AppliedBackdrop(plain: plain, style: style)
        originalBackdrop = backdrop
    }

    /// Puts the image on a backdrop, swaps the current one, or removes it with nil. Marks keep
    /// their place on the screenshot, and each change is one undo step.
    /// - Parameter coalesce: Folds into the previous step, for continuous changes like a slider.
    func setBackdrop(_ style: Backdrop.Style?, wallpaper: CGImage?, coalesce: Bool = false) {
        let plain = backdrop?.plain ?? base
        // Where the screenshot sits moves with padding, inset, ratio and alignment.
        let old = Backdrop.imageOrigin(of: plain, scale: scale, style: backdrop?.style)
        let new = Backdrop.imageOrigin(of: plain, scale: scale, style: style)
        if !coalesce { checkpoint() }
        let shift = CGAffineTransform(translationX: new.x - old.x, y: new.y - old.y)
        annotations = annotations.map { $0.applying(shift) }
        geometry = geometry.concatenating(shift)
        if let style {
            base = Backdrop.compose(plain, scale: scale, style: style, wallpaper: wallpaper)
            backdrop = AppliedBackdrop(plain: plain, style: style)
        } else {
            base = plain
            backdrop = nil
        }
        selectedID = nil
    }

    // MARK: Style

    func setTool(_ newTool: Tool) {
        selectedID = nil
        tool = newTool
        style = style(for: newTool)
        defaults.set(newTool.rawValue, forKey: "editor.toolName")
    }

    /// Changes the current style, and the selected mark's with it.
    /// - Parameter coalesce: A key shared by a run of changes that should undo as one, such as
    ///   dragging through the colour picker.
    func setStyle(coalesce: String? = nil, _ change: (inout MarkStyle) -> Void) {
        change(&style)
        var target = styleTool
        if Self.rectangleTools.contains(target) {
            // The two rectangle tools differ only by fill. A fill picked on either belongs to the
            // one that draws it, and that is the one the next rectangle comes from.
            target = style.fill == .solid ? .filledRectangle : .rectangle
            if Self.rectangleTools.contains(tool), tool != target {
                tool = target
                defaults.set(target.rawValue, forKey: "editor.toolName")
            }
        }
        let before = style(for: target)
        var stored = before
        change(&stored)
        styles[target] = stored
        carrySharedSettings(from: target, before: before, after: stored)
        saveStyles()

        guard selectedID != nil, let selected else {
            style = stored
            return
        }
        if coalesce == nil || coalesce != coalesceKey {
            beginGesture()
        }
        let ids = selectedIDs
        update { list in
            for index in list.indices where ids.contains(list[index].id) {
                var copy = list[index]
                let wasCurved = copy.style.curved
                change(&copy.style)
                // The curved toggle reshapes the selected line or arrow, not only the next one.
                if copy.style.curved != wasCurved, copy.endpoints != nil {
                    copy = copy.style.curved ? copy.withAutomaticBend() : { var c = copy; c.bend = nil; return c }()
                }
                // Zoom is how much larger the loupe is than what it shows, so the loupe follows it.
                if case let .magnifier(source, loupe) = copy.kind, copy.style.size != list[index].style.size {
                    let zoom = min(max(copy.style.size, 1.5), 4)
                    let size = CGSize(width: source.width * zoom, height: source.height * zoom)
                    copy.kind = .magnifier(source: source, loupe: CGRect(
                        x: loupe.midX - size.width / 2, y: loupe.midY - size.height / 2, width: size.width, height: size.height
                    ))
                }
                list[index] = copy
            }
        }
        coalesceKey = coalesce
        // A rectangle switched to a solid fill becomes a filled rectangle, so follow it.
        if let now = self.selected, now.tool != selected.tool {
            style = now.style
        }
    }

    func setColor(_ ink: Ink, coalesce: String? = nil) {
        rememberColor(ink, coalesce: coalesce)
        setStyle(coalesce: coalesce) { $0.color = ink }
    }

    /// Keeps a custom colour within reach. A drag through the colour picker counts once.
    private func rememberColor(_ ink: Ink, coalesce: String?) {
        defer { recentColorKey = coalesce }
        guard !Ink.palette.contains(ink) else { return }
        var colors = recentColors
        if coalesce != nil, coalesce == recentColorKey, !colors.isEmpty { colors.removeFirst() }
        colors.removeAll { $0 == ink }
        colors.insert(ink, at: 0)
        recentColors = Array(colors.prefix(5))
        if let data = try? JSONEncoder().encode(recentColors) { defaults.set(data, forKey: "editor.recentColors") }
    }

    /// Steps the size to the next preset up or down, the way [ and ] do in most drawing apps.
    func stepSize(up: Bool) {
        let presets = styleTool.sizeKind.presets
        let current = style.size
        guard let next = up ? presets.first(where: { $0 > current + 0.01 }) : presets.last(where: { $0 < current - 0.01 })
        else { return }
        setStyle(coalesce: "size-step") { $0.size = next }
        showToast(String(format: L("%d pt"), Int(next)))
    }

    // MARK: Shared settings

    /// A setting that means the same thing across several tools, so changing it on one changes it
    /// on all of them: pick yellow for an arrow and the next rectangle is yellow too.
    private struct SharedSetting {
        let tools: Set<Tool>
        let differs: (MarkStyle, MarkStyle) -> Bool
        let copy: (MarkStyle, inout MarkStyle) -> Void

        init<Value: Equatable>(_ path: WritableKeyPath<MarkStyle, Value>, _ tools: Set<Tool>) {
            self.tools = tools
            differs = { $0[keyPath: path] != $1[keyPath: path] }
            copy = { $1[keyPath: path] = $0[keyPath: path] }
        }
    }

    /// Tools that draw in ink. The highlighter, redaction, and spotlight keep their own colour and
    /// opacity: a red highlighter or a 50% redaction is never what the last arrow meant.
    private static let inkTools: Set<Tool> = [.rectangle, .filledRectangle, .ellipse, .line, .arrow, .text, .counter, .pen]
    private static let rectangleTools: Set<Tool> = [.rectangle, .filledRectangle]
    /// Tools whose size is a line width. A font size or a step number's diameter is not.
    private static let strokeTools: Set<Tool> = [.rectangle, .ellipse, .line, .arrow, .pen]

    private static let sharedSettings: [SharedSetting] = [
        SharedSetting(\.color, inkTools),
        SharedSetting(\.shadow, inkTools),
        SharedSetting(\.opacity, inkTools),
        SharedSetting(\.size, strokeTools),
        SharedSetting(\.dashed, strokeTools),
        SharedSetting(\.curved, [.line, .arrow]),
        SharedSetting(\.cornerRadius, [.rectangle, .filledRectangle]),
    ]

    private func carrySharedSettings(from tool: Tool, before: MarkStyle, after: MarkStyle) {
        for setting in Self.sharedSettings where setting.tools.contains(tool) && setting.differs(before, after) {
            for other in setting.tools where other != tool {
                var style = style(for: other)
                setting.copy(after, &style)
                styles[other] = style
            }
        }
    }

    /// Styles saved before the tools shared their settings can disagree. Line them up with the
    /// tool in hand, so the first switch of tools doesn't change colour behind the person's back.
    private func harmonizeSharedSettings() {
        for setting in Self.sharedSettings {
            let source = setting.tools.contains(tool) ? tool : setting.tools.contains(.arrow) ? .arrow : .rectangle
            let from = style(for: source)
            for other in setting.tools where other != source {
                var style = style(for: other)
                setting.copy(from, &style)
                styles[other] = style
            }
        }
    }

    private func saveStyles() {
        let named = Dictionary(uniqueKeysWithValues: styles.map { ($0.key.rawValue, $0.value) })
        if let data = try? JSONEncoder().encode(named) { defaults.set(data, forKey: "editor.styles") }
    }

    private func adoptSelectionStyle() {
        coalesceKey = nil
        style = selected?.style ?? style(for: tool)
    }

    // MARK: Toast

    func showToast(_ message: String) {
        toastDismissal?.cancel()
        toast = message
        let dismissal = DispatchWorkItem { [weak self] in self?.toast = nil }
        toastDismissal = dismissal
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: dismissal)
    }
}
