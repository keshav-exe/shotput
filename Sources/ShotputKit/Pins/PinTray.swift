import AppKit
import SwiftUI

/// The pinned captures and files, in the notch island (see NotchDrop) or, with pins set to the
/// menu bar, in a popover under the icon. The same content either way: what's pinned and what to
/// do with it along the top, a capture a click away, and the pins in a strip that scrolls sideways.
/// A transient popover, so Esc and clicks elsewhere close it the way they close any popover; a pin
/// that gets used closes it too. ⌘-click, ⇧-click, or Select picks several pins to copy, drag, or
/// unpin together. With more than one kind of thing pinned, filters narrow the strip to one kind,
/// and dragging a pin sideways within the tray reorders it.
@MainActor
final class PinTray: NSObject, NSPopoverDelegate {
    static let shared = PinTray()

    /// The top line, which makes room for the camera in the notch: the title sits to its left and
    /// the buttons to its right, as Clove's tabs do.
    struct Chrome: Equatable {
        var top: CGFloat = 0
        var bar: CGFloat
        /// The camera's width, or none where there isn't one.
        var gap: CGFloat = 0

        static let popover = Chrome(top: 8, bar: 30)

        init(top: CGFloat = 0, bar: CGFloat, gap: CGFloat = 0) {
            self.top = top
            self.bar = bar
            self.gap = gap
        }

        init(_ geometry: NotchGeometry?) {
            guard let geometry, geometry.isHardware else {
                self.init(top: 6, bar: 30)
                return
            }
            self.init(bar: geometry.size.height, gap: geometry.size.width)
        }
    }

    private static let inset: CGFloat = 14
    private static let gap: CGFloat = 10
    private static let bottom: CGFloat = 10
    /// Under the top line: captures on the left, filters on the right.
    private static let rowHeight: CGFloat = 26

    /// Two pins and a good part of a third, so it's plain the strip scrolls.
    static func contentSize(for chrome: Chrome) -> CGSize {
        CGSize(width: max(476, chrome.gap + 264), height: headHeight(chrome) + PinCell.size.height + bottom)
    }

    /// Everything above the strip, and the space under it.
    private static func headHeight(_ chrome: Chrome) -> CGFloat { chrome.top + chrome.bar + 6 + rowHeight + 10 }

    private let model = PinTrayModel()
    private let popover = NSPopover()
    private var observer: Any?
    private var closedAt = Date.distantPast

    private var chrome = Chrome.popover
    private var content: NSView?
    private var strip: PinStripView?
    private var scroll: SidewaysScrollView?
    private var emptyWell: NSView?

    private var picked: [UUID] = []
    private var lastClicked: UUID?

    /// The pins the strip shows, in the tray's order.
    private var visiblePins: [PinStore.Pin] {
        let pins = PinStore.shared.pins
        guard let filter = model.filter else { return pins }
        return pins.filter { $0.kind == filter }
    }

    override init() {
        super.init()
        popover.behavior = .transient
        popover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        popover.delegate = self
        // Dark in either theme, like the island: one tray, wherever it opens.
        popover.appearance = NSAppearance(named: .darkAqua)
        model.tray = self
    }

    func toggle(from button: NSView) {
        if popover.isShown {
            close()
            return
        }
        // A click on the icon closes the transient popover before the icon's own action runs.
        // That click was meant to close it, so it must not open it again.
        guard Date().timeIntervalSince(closedAt) > 0.25 else { return }
        let controller = NSViewController()
        controller.view = makeContent(.popover)
        popover.contentSize = Self.contentSize(for: .popover)
        popover.contentViewController = controller
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        observer = NotificationCenter.default.addObserver(forName: PinStore.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.sync(animated: true) }
        }
    }

    /// Set while the notch island hosts the tray: closing closes the island instead.
    private var notchClose: (() -> Void)?

    func close() {
        if let notchClose {
            notchClose()
        } else {
            popover.performClose(nil)
        }
    }

    /// The tray for the notch island to show. `onClose` is how a used pin, or Esc, closes it.
    func notchContent(_ chrome: Chrome, onClose: @escaping () -> Void) -> NSView {
        if popover.isShown { popover.performClose(nil) }
        notchClose = onClose
        return makeContent(chrome)
    }

    /// The island has closed, or given way to a drag. What it showed stays until it's out of sight.
    func notchDidClose() {
        notchClose = nil
        stopPicking()
    }

    func popoverDidClose(_ notification: Notification) {
        closedAt = Date()
        stopPicking()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        popover.contentViewController = nil
        content = nil
        strip = nil
        scroll = nil
        emptyWell = nil
    }

    // MARK: Content

    private func makeContent(_ chrome: Chrome) -> NSView {
        self.chrome = chrome
        picked = []
        lastClicked = nil
        model.reset()

        let size = Self.contentSize(for: chrome)
        // The island and the popover draw the glass, so the content is a plain view.
        let content = NSView(frame: CGRect(origin: .zero, size: size))

        let head = NSHostingView(rootView: PinTrayHead(model: model, chrome: chrome, inset: Self.inset, rowHeight: Self.rowHeight))
        head.sizingOptions = []
        // The camera's safe area would push the top line out from beside it.
        head.safeAreaRegions = []
        let headHeight = Self.headHeight(chrome)
        head.frame = CGRect(x: 0, y: size.height - headHeight, width: size.width, height: headHeight)
        content.addSubview(head)

        let strip = PinStripView(frame: CGRect(x: 0, y: 0, width: size.width, height: PinCell.size.height))
        strip.layout = PinStripView.Layout(inset: Self.inset, cell: PinCell.size, gap: Self.gap, minimumWidth: size.width)
        strip.onReorder = { [weak self] ids, index in self?.reorder(ids, to: index) }
        let scroll = SidewaysScrollView(frame: CGRect(x: 0, y: Self.bottom, width: size.width, height: PinCell.size.height))
        scroll.documentView = strip
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = false
        scroll.hasVerticalScroller = false
        scroll.horizontalScrollElasticity = .allowed
        scroll.verticalScrollElasticity = .none
        scroll.automaticallyAdjustsContentInsets = false
        content.addSubview(scroll)

        let empty = NSHostingView(rootView: PinTrayEmpty())
        empty.sizingOptions = []
        empty.safeAreaRegions = []
        empty.frame = CGRect(x: Self.inset, y: Self.bottom + 4, width: size.width - Self.inset * 2, height: PinCell.size.height - 4)
        content.addSubview(empty)

        self.content = content
        self.strip = strip
        self.scroll = scroll
        emptyWell = empty
        sync(animated: false)
        return content
    }

    /// Brings the tray in step with the pins in place: what left shrinks away and the rest close
    /// up, what arrived comes in, and the strip stays scrolled where it was.
    func sync(animated: Bool) {
        guard let strip, let scroll else { return }
        let pins = PinStore.shared.pins
        let ids = Set(pins.map(\.id))
        picked.removeAll { !ids.contains($0) }
        if pins.isEmpty { model.isPicking = false }
        model.update(pins)
        model.pickedCount = picked.count

        let shown = visiblePins
        let existing = Dictionary(strip.cells.map { ($0.pin.id, $0) }, uniquingKeysWith: { first, _ in first })
        let kept = Set(shown.map(\.id))
        for cell in strip.cells where !kept.contains(cell.pin.id) { strip.discard(cell, animated: animated) }
        strip.cells = shown.map { pin in
            if let cell = existing[pin.id] {
                cell.refreshPicture()
                return cell
            }
            return makeCell(pin)
        }
        refreshPicking()
        strip.arrange(animated: animated)
        scroll.updateFades()
        scroll.isHidden = pins.isEmpty
        emptyWell?.isHidden = !pins.isEmpty
    }

    private func makeCell(_ pin: PinStore.Pin) -> PinCell {
        let cell = PinCell(pin: pin)
        cell.onClick = { [weak self] flags in self?.clicked(pin, flags: flags) }
        cell.onAction = { [weak self] action in self?.perform(action, on: pin) }
        cell.dragPins = { [weak self] in self?.dragged(from: pin) ?? [pin] }
        cell.onDragEnded = { [weak self] reordered in if !reordered { self?.close() } }
        cell.onNudge = { [weak self] step in self?.nudge(pin, by: step) }
        return cell
    }

    /// What a pin's buttons do. Copying leaves the tray open for more; the rest take you somewhere
    /// else, so it closes.
    private func perform(_ action: PreviewAction, on pin: PinStore.Pin) {
        let store = PinStore.shared
        switch action {
        case .copy:
            store.copy(pin)
        case .annotate, .open:
            close()
            store.open(pin)
        case .reveal:
            close()
            NSWorkspace.shared.activateFileViewerSelecting([store.url(for: pin)])
        case .float:
            close()
            store.loadCapture(pin) { capture in if let capture { FloatingShots.shared.float(capture) } }
        case .save:
            close()
            store.loadCapture(pin) { capture in
                guard let capture else { return }
                DispatchQueue.global(qos: .userInitiated).async {
                    guard let file = capture.fileData() else { return }
                    DispatchQueue.main.async { Output.save(file, relativeTo: nil) { _ in } }
                }
            }
        case .pin:
            break
        }
    }

    // MARK: Filters

    /// What's picked stays picked, even while filtered out of sight.
    fileprivate func show(_ kind: PinStore.Pin.Kind?) {
        model.filter = kind
        lastClicked = nil
        scroll?.contentView.setBoundsOrigin(.zero)
        sync(animated: true)
    }

    // MARK: Order

    /// Pins dropped back in the strip at a position among the pins it shows.
    private func reorder(_ ids: [UUID], to index: Int) {
        let shown = visiblePins.filter { !ids.contains($0.id) }
        let all = PinStore.shared.pins.filter { !ids.contains($0.id) }
        let target: UUID?
        if index < shown.count {
            target = shown[index].id
        } else if let last = shown.last, let position = all.firstIndex(of: last), position + 1 < all.count {
            // After the last pin shown: before whatever follows it, filtered out or not.
            target = all[position + 1].id
        } else {
            target = nil
        }
        PinStore.shared.move(ids, before: target)
        // Dropped back where it was, nothing changed and nobody was told: close the gap it left.
        sync(animated: true)
    }

    private func nudge(_ pin: PinStore.Pin, by step: Int) {
        let shown = visiblePins
        guard let index = shown.firstIndex(of: pin) else { return }
        let destination = min(max(index + step, 0), shown.count - 1)
        guard destination != index else { return }
        // Positions count the pins other than this one, so the destination reads the same both ways.
        reorder([pin.id], to: destination)
    }

    // MARK: Picking

    private func clicked(_ pin: PinStore.Pin, flags: NSEvent.ModifierFlags) {
        if !model.isPicking && !flags.contains(.command) && !flags.contains(.shift) {
            close()
            if flags.contains(.option) {
                PinStore.shared.open(pin)
            } else {
                PinStore.shared.copy(pin)
                HUD.show(pin.isCapture ? L("Copied pinned screenshot") : L("Copied pinned file"))
            }
            return
        }
        model.isPicking = true
        let shown = visiblePins.map(\.id)
        if flags.contains(.shift), let last = lastClicked.flatMap(shown.firstIndex(of:)), let index = shown.firstIndex(of: pin.id) {
            // A range adds to what's picked, the way Finder does.
            for id in shown[min(last, index) ... max(last, index)] where !picked.contains(id) { picked.append(id) }
        } else if let position = picked.firstIndex(of: pin.id) {
            picked.remove(at: position)
        } else {
            picked.append(pin.id)
        }
        lastClicked = pin.id
        refreshPicking()
    }

    private func dragged(from pin: PinStore.Pin) -> [PinStore.Pin] {
        guard model.isPicking, picked.contains(pin.id) else { return [pin] }
        return pickedPins
    }

    /// The picked pins in the order they were picked.
    private var pickedPins: [PinStore.Pin] {
        let pins = PinStore.shared.pins
        return picked.compactMap { id in pins.first { $0.id == id } }
    }

    private func refreshPicking() {
        model.pickedCount = picked.count
        for cell in strip?.cells ?? [] {
            cell.isPicking = model.isPicking
            cell.isSelected = picked.contains(cell.pin.id)
        }
    }

    fileprivate func startPicking() {
        model.isPicking = true
        refreshPicking()
    }

    fileprivate func stopPicking() {
        model.isPicking = false
        picked = []
        lastClicked = nil
        refreshPicking()
    }

    fileprivate func copyPicked() {
        let pins = pickedPins
        guard !pins.isEmpty else { return }
        PinStore.shared.copy(pins)
        close()
        HUD.show(PinTray.copiedMessage(pins))
    }

    fileprivate func unpinPicked() {
        let pins = pickedPins
        stopPicking()
        PinStore.shared.remove(pins)
    }

    /// Whole sentences for each mix, so every one can be translated.
    private static func copiedMessage(_ pins: [PinStore.Pin]) -> String {
        let captures = pins.allSatisfy(\.isCapture)
        let files = !pins.contains(where: \.isCapture)
        if pins.count == 1 { return captures ? L("Copied pinned screenshot") : L("Copied pinned file") }
        let format = captures ? L("Copied %d screenshots") : files ? L("Copied %d files") : L("Copied %d pins")
        return String(format: format, pins.count)
    }

    /// The tray closes first, so the selection isn't drawn under it.
    fileprivate func capture(_ action: HotAction) {
        close()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { action.perform() }
    }

    /// The cells on show, for the development harness.
    var cellsForTesting: [PinCell] { strip?.cells ?? [] }
    func startPickingForTesting(_ count: Int) {
        startPicking()
        visiblePins.prefix(count).forEach { clicked($0, flags: []) }
    }
}

// MARK: - The top of the tray

@MainActor
final class PinTrayModel: ObservableObject {
    struct KindCount: Identifiable, Equatable {
        let kind: PinStore.Pin.Kind
        let count: Int
        var id: PinStore.Pin.Kind { kind }
    }

    @Published var count = 0
    /// Kinds of thing pinned right now, in a fixed order.
    @Published var kinds: [KindCount] = []
    /// The kind the strip shows, or nil for everything. Kept between openings.
    @Published var filter: PinStore.Pin.Kind?
    @Published var isPicking = false
    @Published var pickedCount = 0
    /// Clear was clicked once, and asks before it removes everything.
    @Published var asksToClear = false
    fileprivate weak var tray: PinTray?

    fileprivate func reset() {
        isPicking = false
        pickedCount = 0
        asksToClear = false
    }

    func update(_ pins: [PinStore.Pin]) {
        let counted = PinStore.Pin.Kind.allCases.compactMap { kind in
            let count = pins.filter { $0.kind == kind }.count
            return count > 0 ? KindCount(kind: kind, count: count) : nil
        }
        if count != pins.count { count = pins.count }
        if kinds != counted { kinds = counted }
        // With one kind left there's nothing to narrow down to.
        if let filter, counted.count < 2 || !counted.contains(where: { $0.kind == filter }) { self.filter = nil }
    }
}

/// What's pinned and what to do with it, either side of the camera; under that, captures and filters.
private struct PinTrayHead: View {
    @ObservedObject var model: PinTrayModel
    let chrome: PinTray.Chrome
    let inset: CGFloat
    let rowHeight: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 0) {
                title.frame(maxWidth: .infinity, alignment: .leading)
                Color.clear.frame(width: chrome.gap, height: 1)
                actions.frame(maxWidth: .infinity, alignment: .trailing)
            }
            .padding(.leading, 2)
            .frame(height: chrome.bar)
            .animation(.snappy(duration: 0.2), value: model.isPicking)
            .animation(.snappy(duration: 0.2), value: model.asksToClear)

            ViewThatFits(in: .horizontal) {
                row(titled: true)
                row(titled: false)
            }
            .frame(height: rowHeight)
        }
        .padding(.top, chrome.top)
        // Everything that has an edge lines up with the pins below.
        .padding(.horizontal, inset)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    // MARK: The top line

    private var title: some View {
        HStack(spacing: 6) {
            Text(!model.isPicking ? L("Pinned") : model.pickedCount == 0 ? L("Pick pins") : String(format: L("%d picked"), model.pickedCount))
                .font(.system(size: 13, weight: .semibold).monospacedDigit())
                .contentTransition(.numericText(value: Double(model.pickedCount)))
            if !model.isPicking, model.count > 0 {
                Text(verbatim: "\(model.count)/\(PinStore.limit)")
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText(value: Double(model.count)))
                    .accessibilityLabel(String(format: L("%d of %d pins"), model.count, PinStore.limit))
                    .help(model.count >= PinStore.limit ? L("The oldest pin makes room") : "")
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .animation(reduceMotion ? nil : .snappy(duration: 0.24), value: model.count)
        .animation(reduceMotion ? nil : .snappy(duration: 0.24), value: model.pickedCount)
    }

    @ViewBuilder
    private var actions: some View {
        HStack(spacing: 2) {
            if model.isPicking {
                button("doc.on.doc", L("Copy the picked pins")) { model.tray?.copyPicked() }
                    .disabled(model.pickedCount == 0)
                button("pin.slash", L("Unpin the picked pins")) { model.tray?.unpinPicked() }
                    .disabled(model.pickedCount == 0)
                Button { model.tray?.stopPicking() } label: { pillLabel(L("Done")) }
                    .buttonStyle(QuietButtonStyle(rest: 0.12))
                    .help(L("Stop picking"))
                    .padding(.leading, 4)
            } else if model.asksToClear {
                Button {
                    model.asksToClear = false
                    PinStore.shared.removeAll()
                } label: {
                    pillLabel(L("Unpin all")).foregroundStyle(Color(nsColor: NSColor(hex: 0xFF8A8D)))
                }
                .buttonStyle(QuietButtonStyle(rest: 0.1))
                button("xmark", L("Keep them")) { model.asksToClear = false }
            } else if model.count > 0 {
                button("checkmark.circle", L("Pick several pins, or ⌘-click them")) { model.tray?.startPicking() }
                button("trash", L("Remove every pin")) { model.asksToClear = true }
            }
        }
        .transition(.opacity)
        // Asked and left alone, it stops asking.
        .task(id: model.asksToClear) {
            guard model.asksToClear else { return }
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { model.asksToClear = false }
        }
    }

    private func button(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            EvenIcon(symbol, size: symbol == Icon.close.rawValue ? 9.5 : 13.5)
                .foregroundStyle(.secondary)
                .frame(width: 26, height: 26)
        }
        .buttonStyle(QuietButtonStyle(shape: AnyShape(Circle())))
        .help(label)
        .accessibilityLabel(label)
    }

    private func pillLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11.5, weight: .semibold))
            .lineLimit(1)
            .padding(.horizontal, 10)
            .frame(height: 24)
    }

    // MARK: Captures and filters

    private func row(titled: Bool) -> some View {
        HStack(spacing: 5) {
            capture(.area, L("Area"), "viewfinder", titled)
            capture(.window, L("Window"), "macwindow", titled)
            capture(.text, L("Text"), "text.viewfinder", titled)
            Spacer(minLength: 8)
            if model.kinds.count > 1 { filters }
        }
    }

    private func capture(_ action: HotAction, _ title: String, _ symbol: String, _ titled: Bool) -> some View {
        Button { model.tray?.capture(action) } label: {
            HStack(spacing: 5) {
                EvenIcon(symbol, size: 11, weight: .semibold)
                if titled { Text(title).font(.system(size: 11.5, weight: .semibold)).fixedSize() }
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .frame(height: 24)
        }
        .buttonStyle(QuietButtonStyle(rest: 0.07))
        .help(action.title)
        .accessibilityLabel(action.title)
    }

    /// All, then one for each kind that's pinned, with how many.
    private var filters: some View {
        HStack(spacing: 1) {
            filter(nil) { Text(L("All")) }
                .help(L("Every pin"))
            ForEach(model.kinds) { item in
                filter(item.kind) {
                    HStack(spacing: 3) {
                        EvenIcon(item.kind.symbol, size: 11, weight: .semibold)
                        Text(verbatim: "\(item.count)").monospacedDigit()
                    }
                }
                .help(item.kind.title)
                .accessibilityLabel("\(item.kind.title), \(item.count)")
            }
        }
        .padding(2)
        .background(Color.primary.opacity(0.06), in: .capsule)
        .fixedSize()
    }

    private func filter(_ kind: PinStore.Pin.Kind?, @ViewBuilder label: () -> some View) -> some View {
        let isOn = model.filter == kind
        return Button { model.tray?.show(kind) } label: {
            label()
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(isOn ? .primary : .secondary)
                .padding(.horizontal, 8)
                .frame(height: 20)
        }
        .buttonStyle(QuietButtonStyle(rest: isOn ? 0.14 : 0))
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

/// Nothing pinned yet: where things go, and how they get there.
private struct PinTrayEmpty: View {
    var body: some View {
        VStack(spacing: 7) {
            EvenIcon(.pin, size: 17)
                .foregroundStyle(.tertiary)
                .rotationEffect(.degrees(-18))
            Text(L("Nothing pinned yet"))
                .font(.system(size: 13, weight: .semibold))
            Text(NotchGeometry.hasHardwareNotch ? L("Drag a preview or any file to the notch.") : L("Drag a preview or any file to the top of the screen."))
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            RoundedRectangle(cornerRadius: Metrics.chipRadius, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - The strip

/// A horizontal strip that a plain mouse wheel scrolls too, with edges that fade where more
/// pins are hidden.
private final class SidewaysScrollView: NSScrollView {
    private let fade = CAGradientLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        fade.startPoint = CGPoint(x: 0, y: 0.5)
        fade.endPoint = CGPoint(x: 1, y: 0.5)
        layer?.mask = fade
        contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(boundsChanged), name: NSView.boundsDidChangeNotification, object: contentView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func scrollWheel(with event: NSEvent) {
        let dx = event.scrollingDeltaX, dy = event.scrollingDeltaY
        guard abs(dy) > abs(dx), let document = documentView else {
            super.scrollWheel(with: event)
            return
        }
        let step: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 10
        var origin = contentView.bounds.origin
        origin.x = min(max(origin.x - dy * step, 0), max(document.frame.width - contentView.bounds.width, 0))
        contentView.setBoundsOrigin(origin)
        reflectScrolledClipView(contentView)
    }

    override func layout() {
        super.layout()
        updateFades()
    }

    @objc private func boundsChanged() { updateFades() }

    func updateFades() {
        guard let document = documentView else { return }
        fade.frame = bounds
        let width = max(bounds.width, 1)
        let edge = 28 / width
        let offset = contentView.bounds.minX
        let leading: CGFloat = offset > 1 ? 0 : 1
        let trailing: CGFloat = offset + contentView.bounds.width < document.frame.width - 1 ? 0 : 1
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fade.colors = [
            NSColor.black.withAlphaComponent(leading).cgColor, NSColor.black.cgColor,
            NSColor.black.cgColor, NSColor.black.withAlphaComponent(trailing).cgColor,
        ]
        fade.locations = [0, NSNumber(value: Double(edge)), NSNumber(value: Double(1 - edge)), 1]
        CATransaction.commit()
    }
}

/// The row of pins. It lays the cells out, and takes pins dragged back into it: the others slide
/// apart to show where they'll land, like icons in the Dock, and letting go there reorders them.
final class PinStripView: NSView {
    struct Layout {
        var inset: CGFloat = 14
        var cell = CGSize.zero
        var gap: CGFloat = 10
        var minimumWidth: CGFloat = 476
    }

    var layout = Layout()
    var cells: [PinCell] = []
    /// The dragged pins' ids, and the position among the other pins to put them at.
    var onReorder: (([UUID], Int) -> Void)?

    private var dragged: Set<UUID> = []
    private var gapIndex: Int?

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.shotputPin])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Places every cell, leaving room at the drop position while a drag is over the strip. A cell
    /// new to the strip fades in where it belongs, instead of sliding over from the corner.
    func arrange(animated: Bool) {
        let staying = cells.filter { !dragged.contains($0.pin.id) }
        let slots = gapIndex == nil ? cells.count : staying.count + 1
        let width = layout.inset * 2 + CGFloat(slots) * layout.cell.width + CGFloat(max(slots - 1, 0)) * layout.gap
        setFrameSize(CGSize(width: max(width, layout.minimumWidth), height: layout.cell.height))
        if let clip = enclosingScrollView?.contentView {
            let furthest = max(frame.width - clip.bounds.width, 0)
            if clip.bounds.minX > furthest { clip.setBoundsOrigin(CGPoint(x: furthest, y: clip.bounds.minY)) }
        }

        let step = layout.cell.width + layout.gap
        let placed = gapIndex == nil ? cells : staying
        func origin(_ index: Int) -> CGPoint {
            let slot = gapIndex.map { index >= $0 ? index + 1 : index } ?? index
            return CGPoint(x: layout.inset + CGFloat(slot) * step, y: 0)
        }
        for (index, cell) in placed.enumerated() where cell.superview == nil {
            cell.setFrameOrigin(origin(index))
            cell.alphaValue = 0
            addSubview(cell)
        }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        NSAnimationContext.runAnimationGroup { context in
            context.duration = animated && !reduceMotion ? 0.26 : 0
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1)
            context.allowsImplicitAnimation = true
            for (index, cell) in placed.enumerated() { cell.animator().setFrameOrigin(origin(index)) }
            for cell in cells {
                cell.animator().alphaValue = gapIndex != nil && dragged.contains(cell.pin.id) ? 0 : 1
            }
        }
    }

    /// Brings a pin that's half out of sight all the way in once it's pointed at, so its buttons are
    /// in reach. It moves by less than its hidden part, so the pointer stays on it.
    func reveal(_ cell: PinCell) {
        guard gapIndex == nil, NSEvent.pressedMouseButtons == 0, let scroll = enclosingScrollView else { return }
        let clip = scroll.contentView
        var x = clip.bounds.minX
        if cell.frame.maxX + layout.inset > clip.bounds.maxX { x = cell.frame.maxX + layout.inset - clip.bounds.width }
        if cell.frame.minX - layout.inset < x { x = cell.frame.minX - layout.inset }
        x = min(max(x, 0), max(frame.width - clip.bounds.width, 0))
        guard abs(x - clip.bounds.minX) > 1 else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.28
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1)
            clip.animator().setBoundsOrigin(CGPoint(x: x, y: clip.bounds.minY))
        }
        scroll.reflectScrolledClipView(clip)
    }

    /// An unpinned cell shrinks away where it was while the others close over it.
    func discard(_ cell: PinCell, animated: Bool) {
        cells.removeAll { $0 === cell }
        guard animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let layer = cell.layer else {
            cell.removeFromSuperview()
            return
        }
        // Scaled about its middle, whatever corner AppKit anchors the layer to.
        let middle = CGPoint(x: cell.bounds.width * (0.5 - layer.anchorPoint.x), y: cell.bounds.height * (0.5 - layer.anchorPoint.y))
        var small = CATransform3DMakeTranslation(middle.x * 0.3, middle.y * 0.3, 0)
        small = CATransform3DScale(small, 0.7, 0.7, 1)
        let shrink = CABasicAnimation(keyPath: "transform")
        shrink.toValue = NSValue(caTransform3D: small)
        shrink.duration = 0.18
        shrink.timingFunction = CAMediaTimingFunction(name: .easeOut)
        shrink.fillMode = .forwards
        shrink.isRemovedOnCompletion = false
        layer.add(shrink, forKey: "leave")
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.16
            cell.animator().alphaValue = 0
        }, completionHandler: { MainActor.assumeIsolated { cell.removeFromSuperview() } })
    }

    private func ids(in info: NSDraggingInfo) -> [UUID] {
        (info.draggingPasteboard.pasteboardItems ?? []).compactMap { $0.string(forType: .shotputPin).flatMap(UUID.init(uuidString:)) }
    }

    /// The position among the staying pins that a drop at this point takes.
    private func index(at point: CGPoint) -> Int {
        let staying = cells.filter { !dragged.contains($0.pin.id) }
        let step = layout.cell.width + layout.gap
        let slot = Int(((point.x - layout.inset + layout.gap / 2) / step).rounded(.down))
        return min(max(slot, 0), staying.count)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let moving = ids(in: sender)
        guard !moving.isEmpty, sender.draggingSource is PinCell else { return [] }
        dragged = Set(moving)
        return draggingUpdated(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard !dragged.isEmpty else { return [] }
        let point = convert(sender.draggingLocation, from: nil)
        scrollIfNearEdge(point)
        let target = index(at: point)
        if target != gapIndex {
            gapIndex = target
            arrange(animated: true)
        }
        return .move
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        // Out of the tray: back as they were, and the drag carries the pins to another app.
        gapIndex = nil
        dragged = []
        arrange(animated: true)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let gapIndex, !dragged.isEmpty else { return false }
        let moving = cells.map(\.pin.id).filter(dragged.contains)
        let ordered = moving.isEmpty ? ids(in: sender) : moving
        self.gapIndex = nil
        dragged = []
        onReorder?(ordered, gapIndex)
        return true
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        if gapIndex != nil {
            gapIndex = nil
            dragged = []
            arrange(animated: true)
        }
    }

    /// Near either end of what's showing, the strip scrolls to reveal more places to drop.
    private func scrollIfNearEdge(_ point: CGPoint) {
        guard let clip = enclosingScrollView?.contentView else { return }
        let visible = clip.bounds
        let edge: CGFloat = 36
        var origin = visible.origin
        if point.x < visible.minX + edge {
            origin.x -= 10
        } else if point.x > visible.maxX - edge {
            origin.x += 10
        } else {
            return
        }
        origin.x = min(max(origin.x, 0), max(bounds.width - visible.width, 0))
        clip.setBoundsOrigin(origin)
        enclosingScrollView?.reflectScrolledClipView(clip)
    }
}
