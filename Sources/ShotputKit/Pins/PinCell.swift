import AppKit

/// One pin: a capture, or a dropped file shown by its thumbnail and name. What a click does is the tray's call, since it depends on whether pins
/// are being picked. Dragging drops the file, or every picked file, into any app.
@MainActor
final class PinCell: NSView, NSDraggingSource {
    let pin: PinStore.Pin
    /// A click that wasn't a drag, with the modifiers held.
    var onClick: ((NSEvent.ModifierFlags) -> Void)?
    /// The pins a drag from this cell carries: the picked ones when this is one of them.
    var dragPins: (() -> [PinStore.Pin])?
    /// The drag finished; `reordered` when it was dropped back in the tray to move pins.
    var onDragEnded: ((_ reordered: Bool) -> Void)?
    /// The edit button: opens a picture in the editor.
    var onEdit: (() -> Void)?
    /// Moves this pin one place left or right, for VoiceOver.
    var onNudge: ((_ step: Int) -> Void)?

    var isSelected = false {
        didSet { if isSelected != oldValue { updateChrome() } }
    }

    private let ring = CALayer()
    private let remove: NSButton
    /// Pictures only: the editor, in plain sight instead of behind ⌥-click.
    private let edit: NSButton?
    private let tick = NSImageView()
    private var downAt: CGPoint?
    private var dragged = false
    private var isHovered = false

    init(pin: PinStore.Pin, frame: CGRect) {
        self.pin = pin
        remove = NSButton.glassCircle(.close, label: L("Unpin"), target: nil, action: #selector(unpin))
        remove.controlSize = .small
        edit = pin.isImage ? NSButton.glassCircle(.annotate, label: L("Edit"), target: nil, action: #selector(editPin)) : nil
        edit?.controlSize = .small
        super.init(frame: frame)
        wantsLayer = true
        guard let layer else { return }
        layer.cornerRadius = 10
        layer.cornerCurve = .continuous
        layer.masksToBounds = true
        layer.backgroundColor = Palette.surfaceMuted.cgColor
        if pin.isImage, let thumbnail = PinStore.shared.thumbnail(for: pin) {
            layer.contents = thumbnail
            layer.contentsGravity = .resizeAspectFill
        } else {
            installFile(in: layer)
        }
        ring.frame = bounds
        ring.cornerRadius = 10
        ring.cornerCurve = .continuous
        layer.addSublayer(ring)

        remove.target = self
        addSubview(remove)
        if let edit {
            edit.target = self
            addSubview(edit)
            NSLayoutConstraint.activate([
                edit.topAnchor.constraint(equalTo: topAnchor, constant: 4),
                edit.trailingAnchor.constraint(equalTo: remove.leadingAnchor, constant: -3),
            ])
        }

        // A filled tick in the corner marks a picked pin, as Photos and Finder do.
        tick.image = Icon.checkmark.image(size: 10, weight: .bold, label: L("Selected"))
        tick.imageScaling = .scaleNone
        tick.contentTintColor = .white
        tick.wantsLayer = true
        tick.layer?.backgroundColor = Palette.accent.cgColor
        tick.layer?.cornerRadius = 10
        tick.layer?.borderWidth = 1.5
        tick.layer?.borderColor = NSColor.white.cgColor
        tick.translatesAutoresizingMaskIntoConstraints = false
        addSubview(tick)

        NSLayoutConstraint.activate([
            remove.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            remove.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            tick.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            tick.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            tick.widthAnchor.constraint(equalToConstant: 20),
            tick.heightAnchor.constraint(equalToConstant: 20),
        ])

        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        let when = formatter.localizedString(for: pin.date, relativeTo: Date())
        toolTip = [pin.name ?? pin.appName, when].compactMap { $0 }.joined(separator: ", ")
            + (pin.isImage
                ? L("\nClick to copy, ⌥-click to annotate, ⌘-click to pick several, or drag")
                : L("\nClick to copy, ⌥-click to open, ⌘-click to pick several, or drag"))
        setAccessibilityRole(.button)
        setAccessibilityLabel(pin.name.map { String(format: L("Pinned file %@, %@"), $0, when) } ?? String(format: L("Pinned screenshot, %@"), when))
        setAccessibilityCustomActions([
            NSAccessibilityCustomAction(name: L("Move left")) { [weak self] in self?.onNudge?(-1); return true },
            NSAccessibilityCustomAction(name: L("Move right")) { [weak self] in self?.onNudge?(1); return true },
        ])
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
        updateChrome()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// A file that isn't a picture: its Quick Look thumbnail, or its icon until that's made,
    /// above its name.
    private func installFile(in layer: CALayer) {
        let art = CALayer()
        art.frame = CGRect(x: 12, y: 24, width: bounds.width - 24, height: bounds.height - 32)
        art.contentsGravity = .resizeAspect
        art.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        if let thumbnail = PinStore.shared.thumbnail(for: pin) {
            art.contents = thumbnail
            art.shadowColor = NSColor.black.cgColor
            art.shadowOpacity = 0.18
            art.shadowRadius = 2
            art.shadowOffset = CGSize(width: 0, height: -1)
        } else {
            art.contents = PinStore.shared.icon(for: pin)
        }
        layer.addSublayer(art)

        let name = NSTextField(labelWithString: pin.name ?? "")
        name.font = .systemFont(ofSize: 11, weight: .medium)
        name.textColor = .secondaryLabelColor
        name.alignment = .center
        name.lineBreakMode = .byTruncatingMiddle
        name.frame = CGRect(x: 8, y: 5, width: bounds.width - 16, height: 15)
        addSubview(name, positioned: .below, relativeTo: nil)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseEntered(with event: NSEvent) { isHovered = true; updateChrome() }
    override func mouseExited(with event: NSEvent) { isHovered = false; updateChrome() }

    private func updateChrome() {
        remove.isHidden = !isHovered || isSelected
        edit?.isHidden = !isHovered || isSelected
        tick.isHidden = !isSelected
        setAccessibilitySelected(isSelected)
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.15)
        ring.borderWidth = isSelected ? 3 : isHovered ? 2 : 0.5
        ring.borderColor = isSelected || isHovered ? Palette.accent.cgColor : NSColor.labelColor.withAlphaComponent(0.12).cgColor
        CATransaction.commit()
    }

    override func mouseDown(with event: NSEvent) {
        downAt = event.locationInWindow
        dragged = false
        layer?.opacity = 0.8
    }

    override func mouseDragged(with event: NSEvent) {
        guard !dragged, let downAt, downAt.distance(to: event.locationInWindow) > 4 else { return }
        dragged = true
        layer?.opacity = 1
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
            item.setDraggingFrame(bounds.offsetBy(dx: offset, dy: -offset), contents: image)
            return item
        }
        beginDraggingSession(with: items, event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        layer?.opacity = 1
        defer { downAt = nil }
        guard !dragged, downAt != nil, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onClick?(event.modifierFlags)
    }

    @objc private func editPin() {
        onEdit?()
    }

    @objc private func unpin() {
        // The tray stays open and redraws without this pin.
        PinStore.shared.remove(pin)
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
