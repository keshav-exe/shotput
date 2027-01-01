import AppKit
import SwiftUI

/// What the controls over a picture can do, on a preview and in the pin tray.
enum PreviewAction: CaseIterable {
    case annotate, copy, save, float, pin, open, reveal

    /// A preview's, in the order its dock shows them.
    static let onPreview: [PreviewAction] = [.annotate, .copy, .save, .float, .pin]
    /// A pinned picture's. Unpinning is the button in the corner.
    static let onPinnedImage: [PreviewAction] = [.annotate, .copy, .save, .float]
    /// Any other pinned file's.
    static let onPinnedFile: [PreviewAction] = [.open, .copy, .reveal]

    var icon: Icon {
        switch self {
        case .annotate: .annotate
        case .copy: .copy
        case .save: .save
        case .float: .float
        case .pin: .pin
        case .open: .arrow
        case .reveal: .folder
        }
    }

    var label: String {
        switch self {
        case .annotate: L("Annotate")
        case .copy: L("Copy again")
        case .save: L("Save")
        case .float: L("Float on screen")
        case .pin: L("Pin")
        case .open: L("Open")
        case .reveal: L("Show in Finder")
        }
    }
}

@MainActor
final class PreviewDockModel: ObservableObject {
    @Published var isVisible = false
    /// The pointer's distance along the dock, while it is over it.
    @Published var pointerX: CGFloat?
    @Published var pointsAtClose = false
    @Published var copied = false
}

/// Where the controls sit on a card, top-left origin. The view draws them here and the host
/// answers clicks here, so the rest of the card stays free for clicking and dragging.
struct PreviewDockLayout {
    static let padding: CGFloat = 4

    let size: CGSize
    var count = PreviewAction.onPreview.count
    /// A pin in the tray: the same controls, a size down.
    var isCompact = false

    var inset: CGFloat { isCompact ? 6 : 8 }
    var closeSide: CGFloat { isCompact ? 26 : 30 }
    /// How big each icon looks (see EvenIcon).
    var symbolSize: CGFloat { isCompact ? 14.5 : 17 }

    /// Square, and as big as the card has room for.
    var cell: CGFloat {
        min(isCompact ? 34 : 40, (size.width - inset * 2 - Self.padding * 2) / CGFloat(count))
    }

    var dock: CGRect {
        let width = cell * CGFloat(count) + Self.padding * 2
        let height = cell + Self.padding * 2
        return CGRect(x: (size.width - width) / 2, y: size.height - inset - height, width: width, height: height)
    }

    var close: CGRect {
        CGRect(x: size.width - inset - closeSide, y: inset, width: closeSide, height: closeSide)
    }

    func center(of index: Int) -> CGFloat { Self.padding + cell * (CGFloat(index) + 0.5) }

    /// Where the name of the action pointed at sits, just above the dock.
    var captionY: CGFloat { dock.minY - (isCompact ? 26 : 28) }

    func index(at x: CGFloat) -> Int {
        min(max(Int((x - Self.padding) / cell), 0), count - 1)
    }
}

/// Holds the controls over a preview or a pin. It tracks the pointer itself: previews live in a panel that
/// never becomes key, where hover has to work all the same.
final class PreviewDockHost: NSHostingView<PreviewDock> {
    let model: PreviewDockModel
    private let count: Int
    private let isCompact: Bool

    init(
        actions: [PreviewAction] = PreviewAction.onPreview, closeLabel: String = L("Dismiss"), isCompact: Bool = false,
        onAction: @escaping (PreviewAction) -> Void, onClose: @escaping () -> Void
    ) {
        let model = PreviewDockModel()
        self.model = model
        count = actions.count
        self.isCompact = isCompact
        super.init(rootView: PreviewDock(
            model: model, actions: actions, closeLabel: closeLabel, isCompact: isCompact, onAction: onAction, onClose: onClose
        ))
        sizingOptions = []
        // In the notch, the camera's safe area would push the controls down.
        safeAreaRegions = []
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self
        ))
    }

    @available(*, unavailable)
    required init(rootView: PreviewDock) { fatalError("init(rootView:) is not used") }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private var controls: PreviewDockLayout { PreviewDockLayout(size: bounds.size, count: count, isCompact: isCompact) }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let p = convert(point, from: superview)
        let layout = controls
        guard model.isVisible, layout.dock.contains(p) || layout.close.contains(p) else { return nil }
        return super.hitTest(point)
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        follow(event)
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        follow(event)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        model.pointerX = nil
        model.pointsAtClose = false
    }

    private func follow(_ event: NSEvent) { point(at: convert(event.locationInWindow, from: nil)) }

    func point(at p: CGPoint) {
        let layout = controls
        let x = layout.dock.contains(p) ? p.x - layout.dock.minX : nil
        if model.pointerX != x { model.pointerX = x }
        let close = layout.close.contains(p)
        if model.pointsAtClose != close { model.pointsAtClose = close }
    }
}

/// The controls over a preview: its actions in one glass dock, and dismiss in the corner. A
/// highlight slides between the actions with the pointer, the icons near it swell, and the one
/// pointed at says what it does.
struct PreviewDock: View {
    @ObservedObject var model: PreviewDockModel
    let actions: [PreviewAction]
    let closeLabel: String
    let isCompact: Bool
    let onAction: (PreviewAction) -> Void
    let onClose: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Over the glass, so white symbols read on a white screenshot as well as a dark one. A tint
    /// would do it, but macOS fades tints in a window that isn't key, and a preview never is.
    private static let smoke = Color(nsColor: NSColor(hex: 0x191917, alpha: 0.58))

    var body: some View {
        GeometryReader { proxy in
            let layout = PreviewDockLayout(size: proxy.size, count: actions.count, isCompact: isCompact)
            let hovered = model.pointerX.map(layout.index(at:))
            ZStack(alignment: .topLeading) {
                dock(layout, hovered: hovered)
                    .frame(width: layout.dock.width, height: layout.dock.height)
                    .scaleEffect(shown || reduceMotion ? 1 : 0.86, anchor: .bottom)
                    .offset(x: layout.dock.minX, y: layout.dock.minY + (shown || reduceMotion ? 0 : 14))
                caption(hovered)
                    .frame(width: proxy.size.width)
                    .offset(y: layout.captionY)
                close
                    .frame(width: layout.close.width, height: layout.close.height)
                    .scaleEffect(shown || reduceMotion ? 1 : 0.6)
                    .offset(x: layout.close.minX, y: layout.close.minY)
            }
            .opacity(shown ? 1 : 0)
            .animation(reduceMotion ? .easeOut(duration: 0.12) : .spring(duration: 0.32, bounce: 0.28), value: shown)
        }
        .accessibilityElement(children: .contain)
    }

    private var shown: Bool { model.isVisible }

    /// A capture is on the clipboard already, so a preview copies it again. A pin is just copied.
    private func name(_ action: PreviewAction) -> String {
        action == .copy && isCompact ? L("Copy") : action.label
    }

    private func dock(_ layout: PreviewDockLayout, hovered: Int?) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(actions.enumerated()), id: \.offset) { index, action in
                let done = action == .copy && model.copied
                Button { onAction(action) } label: {
                    EvenIcon(done ? .checkmark : action.icon, size: layout.symbolSize)
                        .foregroundStyle(done ? Color(nsColor: NSColor(hex: 0x5BD99A)) : .white)
                        .contentTransition(.symbolEffect(.replace))
                        .scaleEffect(swell(index, layout))
                        // Each icon arrives a beat after the one before it.
                        .offset(y: shown || reduceMotion ? 0 : 10)
                        .animation(reduceMotion ? nil : .spring(duration: 0.34, bounce: 0.4).delay(shown ? Double(index) * 0.022 : 0), value: shown)
                        .frame(width: layout.cell, height: layout.cell)
                        .contentShape(Rectangle())
                }
                .buttonStyle(DockButtonStyle())
                .accessibilityLabel(name(action))
            }
        }
        .padding(PreviewDockLayout.padding)
        .background(alignment: .leading) {
            // One highlight for the whole dock. It leans toward the pointer, so it feels held.
            let x = hovered.map { layout.center(of: $0) } ?? layout.dock.width / 2
            let lean = reduceMotion ? 0 : ((model.pointerX ?? x) - x) * 0.18
            Capsule()
                .fill(.white.opacity(0.24))
                .frame(width: layout.cell, height: layout.cell)
                .scaleEffect(hovered == nil ? 0.7 : 1)
                .opacity(hovered == nil ? 0 : 1)
                .offset(x: x + lean - layout.cell / 2)
        }
        .background(Capsule().fill(Self.smoke))
        .glassEffect(.regular, in: .capsule)
        .animation(reduceMotion ? nil : .spring(duration: 0.26, bounce: 0.22), value: model.pointerX)
        .animation(.snappy(duration: 0.2), value: model.copied)
    }

    /// The icon under the pointer is biggest and its neighbours follow, as in the Dock.
    private func swell(_ index: Int, _ layout: PreviewDockLayout) -> CGFloat {
        guard !reduceMotion, let x = model.pointerX else { return 1 }
        let distance = abs(x - layout.center(of: index)) / (layout.cell * 1.6)
        return 1 + 0.24 * max(0, 1 - distance)
    }

    /// What the action under the pointer does. Instant, where a tooltip makes you wait.
    private func caption(_ hovered: Int?) -> some View {
        let text = hovered.map { actions[$0] == .copy && model.copied ? L("Copied") : name(actions[$0]) }
        return Text(text ?? " ")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.white)
            .contentTransition(.opacity)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 9)
            .frame(height: 22)
            .background(Capsule().fill(.black.opacity(0.62)))
            .opacity(text == nil ? 0 : 1)
            .scaleEffect(text == nil && !reduceMotion ? 0.9 : 1, anchor: .bottom)
            .animation(.snappy(duration: 0.18), value: text)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private var close: some View {
        Button(action: onClose) {
            EvenIcon(.close, size: isCompact ? 8.5 : 10, weight: .bold)
                .foregroundStyle(.white)
                .rotationEffect(.degrees(model.pointsAtClose && !reduceMotion ? 90 : 0))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Circle().fill(.white.opacity(model.pointsAtClose ? 0.24 : 0)))
                .contentShape(Circle())
        }
        .buttonStyle(DockButtonStyle())
        .background(Circle().fill(Self.smoke))
        .glassEffect(.regular, in: .circle)
        .scaleEffect(model.pointsAtClose && !reduceMotion ? 1.08 : 1)
        .animation(.spring(duration: 0.28, bounce: 0.3), value: model.pointsAtClose)
        .accessibilityLabel(closeLabel)
    }
}

/// Gives under the press at once, and springs back.
private struct DockButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.84 : 1)
            .opacity(configuration.isPressed ? 0.7 : 1)
            .animation(configuration.isPressed ? .easeOut(duration: 0.06) : .spring(duration: 0.3, bounce: 0.45), value: configuration.isPressed)
    }
}
