import AppKit
import SwiftUI

/// What a preview's controls can do, in the order the dock shows them.
enum PreviewAction: CaseIterable {
    case annotate, copy, save, float, pin

    var icon: Icon {
        switch self {
        case .annotate: .annotate
        case .copy: .copy
        case .save: .save
        case .float: .float
        case .pin: .pin
        }
    }

    var label: String {
        switch self {
        case .annotate: L("Annotate")
        case .copy: L("Copy again")
        case .save: L("Save")
        case .float: L("Float on screen")
        case .pin: L("Pin to the menu bar")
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
    static let inset: CGFloat = 8
    static let closeSide: CGFloat = 30

    let size: CGSize

    /// Square, and as big as the card has room for.
    var cell: CGFloat {
        let count = CGFloat(PreviewAction.allCases.count)
        return min(40, (size.width - Self.inset * 2 - Self.padding * 2) / count)
    }

    var dock: CGRect {
        let width = cell * CGFloat(PreviewAction.allCases.count) + Self.padding * 2
        let height = cell + Self.padding * 2
        return CGRect(x: (size.width - width) / 2, y: size.height - Self.inset - height, width: width, height: height)
    }

    var close: CGRect {
        CGRect(x: size.width - Self.inset - Self.closeSide, y: Self.inset, width: Self.closeSide, height: Self.closeSide)
    }

    func center(of index: Int) -> CGFloat { Self.padding + cell * (CGFloat(index) + 0.5) }

    func index(at x: CGFloat) -> Int {
        min(max(Int((x - Self.padding) / cell), 0), PreviewAction.allCases.count - 1)
    }
}

/// Holds the controls over a preview. It tracks the pointer itself: previews live in a panel that
/// never becomes key, where hover has to work all the same.
final class PreviewDockHost: NSHostingView<PreviewDock> {
    let model: PreviewDockModel

    init(onAction: @escaping (PreviewAction) -> Void, onClose: @escaping () -> Void) {
        let model = PreviewDockModel()
        self.model = model
        super.init(rootView: PreviewDock(model: model, onAction: onAction, onClose: onClose))
        sizingOptions = []
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self
        ))
    }

    @available(*, unavailable)
    required init(rootView: PreviewDock) { fatalError("init(rootView:) is not used") }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let p = convert(point, from: superview)
        let layout = PreviewDockLayout(size: bounds.size)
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
        let layout = PreviewDockLayout(size: bounds.size)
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
    let onAction: (PreviewAction) -> Void
    let onClose: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let actions = PreviewAction.allCases
    /// Over the glass, so white symbols read on a white screenshot as well as a dark one. A tint
    /// would do it, but macOS fades tints in a window that isn't key, and a preview never is.
    private static let smoke = Color(nsColor: NSColor(hex: 0x191917, alpha: 0.58))

    var body: some View {
        GeometryReader { proxy in
            let layout = PreviewDockLayout(size: proxy.size)
            let hovered = model.pointerX.map(layout.index(at:))
            ZStack(alignment: .topLeading) {
                dock(layout, hovered: hovered)
                    .frame(width: layout.dock.width, height: layout.dock.height)
                    .scaleEffect(shown || reduceMotion ? 1 : 0.86, anchor: .bottom)
                    .offset(x: layout.dock.minX, y: layout.dock.minY + (shown || reduceMotion ? 0 : 14))
                caption(hovered)
                    .frame(width: proxy.size.width)
                    .offset(y: layout.dock.minY - 28)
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

    private func dock(_ layout: PreviewDockLayout, hovered: Int?) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(Self.actions.enumerated()), id: \.offset) { index, action in
                let done = action == .copy && model.copied
                Button { onAction(action) } label: {
                    Image(systemName: (done ? Icon.checkmark : action.icon).rawValue)
                        .font(.system(size: 16, weight: .medium))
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
                .accessibilityLabel(action.label)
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
        let text = hovered.map { Self.actions[$0] == .copy && model.copied ? L("Copied") : Self.actions[$0].label }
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
            Image(systemName: Icon.close.rawValue)
                .font(.system(size: 12, weight: .bold))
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
        .accessibilityLabel(L("Dismiss"))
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
