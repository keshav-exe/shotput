import AppKit

/// One pin in the tray: its picture, or its file's thumbnail, with the same controls a fresh
/// preview has, and under it what it is and when it was pinned. What a click does is the tray's
/// call, since it depends on whether pins are being picked. Dragging drops the file, or every
/// picked file, into any app.
@MainActor
final class PinCell: NSView, NSDraggingSource {
    static let picture = CGSize(width: 168, height: 112)
    /// The line under the picture.
    private static let captionHeight: CGFloat = 22
    static let size = CGSize(width: picture.width, height: picture.height + captionHeight)

    let pin: PinStore.Pin
    /// A click that wasn't a drag, with the modifiers held.
    var onClick: ((NSEvent.ModifierFlags) -> Void)?
    /// One of the dock's buttons, or the same from the menu.
    var onAction: ((PreviewAction) -> Void)?
    /// The pins a drag from this cell carries: the picked ones when this is one of them.
    var dragPins: (() -> [PinStore.Pin])?
    /// The drag finished; `reordered` when it was dropped back in the tray to move pins.
    var onDragEnded: ((_ reordered: Bool) -> Void)?
    /// Moves this pin one place left or right, for VoiceOver.
    var onNudge: ((_ step: Int) -> Void)?

    /// Every pin shows a circle to fill while several are being picked.
    var isPicking = false {
        didSet { if isPicking != oldValue { updateChrome() } }
    }

    var isSelected = false {
        didSet { if isSelected != oldValue { updateChrome() } }
    }

    private let card = NSView()
    private let scrim = CAGradientLayer()
    private let ring = CALayer()
    private let art = CALayer()
    private let tick = NSImageView()
    private var showsIcon = false
    private lazy var dock = PreviewDockHost(
        actions: pin.isImage ? PreviewAction.onPinnedImage : PreviewAction.onPinnedFile,
        closeLabel: L("Unpin"), isCompact: true,
        onAction: { [weak self] in self?.perform($0) },
        onClose: { [weak self] in self?.unpin() }
    )
    private var downAt: CGPoint?
    private var dragged = false
    private var isHovered = false

    init(pin: PinStore.Pin) {
        self.pin = pin
        super.init(frame: CGRect(origin: .zero, size: Self.size))
        wantsLayer = true
        installCard()
        installCaption()

        let when = Self.age(of: pin)
        toolTip = [pin.name ?? pin.appName, when].compactMap { $0 }.joined(separator: ", ")
            + (pin.isImage
                ? L("\nClick to copy, ⌥-click to annotate, ⌘-click to pick several, or drag")
                : L("\nClick to copy, ⌥-click to open, ⌘-click to pick several, or drag"))
        setAccessibilityRole(.button)
        setAccessibilityLabel(pin.name.map { String(format: L("Pinned file %@, %@"), $0, when) } ?? String(format: L("Pinned screenshot, %@"), when))
        let actions = pin.isImage ? PreviewAction.onPinnedImage : PreviewAction.onPinnedFile
        setAccessibilityCustomActions(actions.map { action in
            NSAccessibilityCustomAction(name: action == .copy ? L("Copy") : action.label) { [weak self] in self?.perform(action); return true }
        } + [
            NSAccessibilityCustomAction(name: L("Unpin")) { [weak self] in self?.unpin(); return true },
            NSAccessibilityCustomAction(name: L("Move left")) { [weak self] in self?.onNudge?(-1); return true },
            NSAccessibilityCustomAction(name: L("Move right")) { [weak self] in self?.onNudge?(1); return true },
        ])
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
        updateChrome()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    // MARK: Building

    private func installCard() {
        card.frame = CGRect(x: 0, y: Self.captionHeight, width: Self.picture.width, height: Self.picture.height)
        card.wantsLayer = true
        addSubview(card)
        guard let layer = card.layer else { return }
        layer.cornerRadius = Metrics.chipRadius
        layer.cornerCurve = .continuous
        layer.masksToBounds = true

        layer.addSublayer(art)
        refreshPicture()

        scrim.frame = card.bounds
        // Darkest under the dock, as on a preview, so the picture stays readable behind its controls.
        scrim.colors = [0.5, 0.12, 0.2].map { NSColor(hex: 0x191917, alpha: $0).cgColor }
        scrim.locations = [0, 0.6, 1]
        scrim.opacity = 0
        layer.addSublayer(scrim)

        dock.frame = card.bounds
        card.addSubview(dock)

        // A filled tick in the corner marks a picked pin, as Photos and Finder do.
        tick.frame = CGRect(x: 8, y: card.bounds.height - 30, width: 22, height: 22)
        tick.imageScaling = .scaleNone
        tick.contentTintColor = .white
        tick.wantsLayer = true
        tick.layer?.cornerRadius = 11
        tick.layer?.borderWidth = 1.5
        tick.layer?.borderColor = NSColor.white.cgColor
        card.addSubview(tick)

        ring.frame = card.bounds
        ring.cornerRadius = Metrics.chipRadius
        ring.cornerCurve = .continuous
        ring.zPosition = 1
        layer.addSublayer(ring)
    }

    /// The file's own name, or the app it was captured in, and how long ago.
    private func installCaption() {
        func label(_ text: String, weight: NSFont.Weight, color: NSColor) -> NSTextField {
            let field = NSTextField(labelWithString: text)
            field.font = .systemFont(ofSize: 11, weight: weight)
            field.textColor = color
            field.lineBreakMode = .byTruncatingMiddle
            field.sizeToFit()
            addSubview(field)
            return field
        }
        let when = label(Self.age(of: pin), weight: .regular, color: .secondaryLabelColor)
        when.frame.origin = CGPoint(x: bounds.width - when.frame.width - 2, y: 0)
        let name = label(pin.name ?? pin.appName ?? L("Screenshot"), weight: .medium, color: .labelColor)
        name.frame = CGRect(x: 2, y: 0, width: min(name.frame.width, when.frame.minX - 8), height: name.frame.height)
    }

    private static func age(of pin: PinStore.Pin) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        formatter.dateTimeStyle = .named
        // A pin made this instant can read as a moment in the future.
        return formatter.localizedString(for: min(pin.date, Date()), relativeTo: Date())
    }

    /// The pin's picture. A file shows its icon until Quick Look has drawn its thumbnail.
    func refreshPicture() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let thumbnail = PinStore.shared.thumbnail(for: pin)
        if let thumbnail, pin.isImage {
            art.frame = card.bounds
            // A banner or a tall page shows whole; anything near the card's shape fills it.
            let ratio = CGFloat(thumbnail.width) / CGFloat(max(thumbnail.height, 1))
            art.contentsGravity = ratio > 2.6 || ratio < 0.5 ? .resizeAspect : .resizeAspectFill
            art.contents = thumbnail
        } else {
            guard thumbnail != nil || !showsIcon else { return }
            art.frame = card.bounds.insetBy(dx: 16, dy: 14)
            art.contentsGravity = .resizeAspect
            art.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
            art.contents = thumbnail ?? PinStore.shared.icon(for: pin)
            art.shadowColor = NSColor.black.cgColor
            art.shadowOpacity = 0.3
            art.shadowRadius = 5
            art.shadowOffset = CGSize(width: 0, height: -2)
            showsIcon = thumbnail == nil
        }
    }

    // MARK: State

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateChrome()
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateChrome()
        (superview as? PinStripView)?.reveal(self)
    }
    override func mouseExited(with event: NSEvent) { isHovered = false; updateChrome() }

    /// The controls step aside while pins are being picked: a click picks then.
    private func updateChrome() {
        let showsControls = isHovered && !isPicking
        setAccessibilitySelected(isSelected)
        tick.isHidden = !isPicking
        tick.image = isSelected ? Icon.checkmark.image(size: 10, weight: .bold, label: L("Selected")) : nil
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.18)
            card.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.07).cgColor
            tick.layer?.backgroundColor = isSelected ? Palette.accent.cgColor : NSColor.black.withAlphaComponent(0.28).cgColor
            scrim.opacity = showsControls ? 1 : 0
            ring.borderWidth = isSelected ? 2.5 : 1
            ring.borderColor = isSelected
                ? Palette.accent.cgColor
                : NSColor.labelColor.withAlphaComponent(isHovered ? 0.3 : 0.1).cgColor
            CATransaction.commit()
        }
        guard dock.model.isVisible != showsControls else { return }
        dock.model.isVisible = showsControls
        // Pins slide under a still pointer as the strip scrolls, so look where it is.
        if showsControls, let window {
            dock.point(at: dock.convert(window.mouseLocationOutsideOfEventStream, from: nil))
        } else {
            dock.model.pointerX = nil
            dock.model.pointsAtClose = false
        }
    }

    /// Shows the controls as if pointed at, for the development harness.
    func hoverForTesting(at point: CGPoint) {
        isHovered = true
        updateChrome()
        (superview as? PinStripView)?.reveal(self)
        dock.point(at: point)
    }

    // MARK: Actions

    private func perform(_ action: PreviewAction) {
        if action == .copy {
            // The tray stays, so the check lands where the click did and then turns back.
            dock.model.copied = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.3) { [weak self] in self?.dock.model.copied = false }
        }
        onAction?(action)
    }

    @objc private func unpin() {
        // The tray stays open and closes up over the gap.
        PinStore.shared.remove(pin)
    }

    @objc private func performFromMenu(_ sender: NSMenuItem) {
        if let action = sender.representedObject as? PreviewAction { perform(action) }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        var actions = pin.isImage ? PreviewAction.onPinnedImage : PreviewAction.onPinnedFile
        if !actions.contains(.reveal) { actions.append(.reveal) }
        for action in actions {
            let item = menu.addItem(withTitle: action == .copy ? L("Copy") : action == .save ? L("Save…") : action.label, action: #selector(performFromMenu(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = action
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: L("Unpin"), action: #selector(unpin), keyEquivalent: "").target = self
        return menu
    }

    // MARK: Clicking and dragging

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        downAt = event.locationInWindow
        dragged = false
        card.layer?.opacity = 0.8
    }

    override func mouseDragged(with event: NSEvent) {
        guard !dragged, let downAt, downAt.distance(to: event.locationInWindow) > 4 else { return }
        dragged = true
        card.layer?.opacity = 1
        let pins = dragPins?() ?? [pin]
        // A small fanned stack under the pointer, one image per pin.
        let items = pins.enumerated().map { index, pin -> NSDraggingItem in
            // The file for other apps, and the pin's id for reordering in the tray.
            let entry = NSPasteboardItem()
            entry.setString(PinStore.shared.url(for: pin).absoluteString, forType: .fileURL)
            entry.setString(pin.id.uuidString, forType: .shotputPin)
            let item = NSDraggingItem(pasteboardWriter: entry)
            let offset = CGFloat(min(index, 4)) * 6
            let image = PinStore.shared.thumbnail(for: pin).map { NSImage(cgImage: $0, size: .zero) } ?? PinStore.shared.icon(for: pin)
            item.setDraggingFrame(card.frame.offsetBy(dx: offset, dy: -offset), contents: image)
            return item
        }
        beginDraggingSession(with: items, event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        card.layer?.opacity = 1
        defer { downAt = nil }
        guard !dragged, downAt != nil, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onClick?(event.modifierFlags)
    }

    /// Other apps get a copy; within the tray a drop moves the pin.
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? [.copy, .move] : .copy
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        onDragEnded?(operation == .move)
    }
}

extension NSPasteboard.PasteboardType {
    /// A pin being dragged within Shotput, by its id.
    static let shotputPin = NSPasteboard.PasteboardType("app.shotput.pin")
}
