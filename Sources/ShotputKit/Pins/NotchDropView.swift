import AppKit
import SwiftUI

/// Hosts the island, edge to edge in its canvas.
final class NotchDropHostingView: NSHostingView<NotchDropView> {
    init(model: NotchDropModel) {
        super.init(rootView: NotchDropView(model: model))
        safeAreaRegions = []
    }

    @available(*, unavailable)
    required init(rootView: NotchDropView) { fatalError("init(rootView:) is not used") }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// The notch takes the first click even while another app is active, so a click opens the
    /// tray instead of only waking Shotput.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// The island, hanging from the top of a canvas the size of its largest state.
struct NotchDropView: View {
    let model: NotchDropModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let canvas = NotchGeometry.canvas

    var body: some View {
        ZStack(alignment: .top) {
            Group {
                if model.isMenuBar { MenuBarCard(model: model) } else { island }
            }
            .frame(width: Self.canvas.width, height: Self.canvas.height, alignment: .top)
            .padding(.top, model.geometry?.topInset ?? 0)

            // Clove is wearing its own ears: the pins sit just past them, like a second live activity.
            if model.showsSideBubble, model.isResting, !model.isMenuBar {
                SideBubble(model: model)
                    .padding(.top, (model.notchSize.height - NotchDropModel.sideBubbleSize.height) / 2)
                    .offset(x: model.sideBubbleOffset)
                    .transition(reduceMotion ? .opacity : .bubble)
            }
        }
        .frame(width: Self.canvas.width, height: Self.canvas.height, alignment: .top)
        .animation(motion, value: model.phase)
        .animation(motion, value: model.size)
        .animation(motion, value: model.showsSideBubble)
        // Local, not preferred: in the guide's scene this mustn't turn the whole window dark.
        .environment(\.colorScheme, .dark)
    }

    /// The island is a physical thing, so it moves on springs, which also carry their speed through
    /// when you change your mind halfway. Growing has a touch of give, the way the Dynamic Island
    /// settles; shrinking is quicker and lands without overshoot, since it's only getting out of the
    /// way. With Reduce Motion it simply changes.
    private var motion: Animation? {
        if reduceMotion { return nil }
        switch model.phase {
        case .hidden, .badge: return .spring(response: 0.3, dampingFraction: 1)
        case .armed: return .spring(response: 0.38, dampingFraction: 0.88)
        default: return .spring(response: 0.4, dampingFraction: 0.8)
        }
    }

    /// The glass arrives late and leaves early, so it's only seen still.
    private func glassFade(showing: Bool, early: Double = 0) -> Animation? {
        if reduceMotion { return nil }
        return showing ? .easeOut(duration: 0.18 - early).delay(0.22 - early) : .easeOut(duration: 0.06)
    }

    /// The glass goes only once the black has covered it, or what's behind would flash through.
    private var paneLeaving: Animation? { reduceMotion ? nil : .linear(duration: 0.01).delay(0.07) }

    /// The island's outline, hung from the top centre of the canvas. Only this animates: the canvas
    /// and everything laid out in it stay put, so the island can only ever grow out of the notch,
    /// evenly to both sides.
    private var shape: NotchShape {
        NotchShape(topRadius: model.shoulderRadius, bottomRadius: model.bottomRadius, isFloating: model.isFloating, hanging: model.size)
    }

    private var island: some View {
        let isAway = model.phase == .hidden && !model.isHardware
        return ZStack(alignment: .top) {
            background
            Color.clear
                .overlay(alignment: .top) { content }
                .clipShape(shape)
        }
        .contentShape(shape)
        // On a notch the closed island is the notch. Elsewhere it waits out of sight.
        .opacity(isAway ? 0 : 1)
        .scaleEffect(isAway && !reduceMotion ? 0.82 : 1, anchor: .top)
        .accessibilityElement(children: .contain)
    }

    /// Solid black while it moves, glass once it has landed.
    private var background: some View {
        let expanded = model.isPanel
        return ZStack {
            GlassShadow(shape: shape, opacity: expanded ? 0.32 : 0, radius: 22, y: 10)
            // Black at the camera, clearing away from it. Nothing behind the black until the
            // island is nearly open.
            LiquidGlass(shape: shape, height: model.size.height, camera: model.isFloating ? nil : model.notchSize)
                .animation(expanded ? glassFade(showing: true, early: 0.06) : paneLeaving) { $0.opacity(expanded ? 1 : 0) }
            // Solid while closed, so the tucked island is the notch's own black. It also stays solid
            // while the shape grows or shrinks: glass reshaped every frame smears into a grey slab
            // with a ghost of the tray in it. So the island morphs as crisp black, the glass shows
            // through once it has nearly opened, and goes dark again the instant it starts to close.
            shape
                .fill(.black)
                .animation(glassFade(showing: expanded)) { $0.opacity(expanded ? 0 : 1) }
        }
    }

    /// Each state lays out at its final size the moment it arrives, pinned to the top centre, so
    /// the island grows around it like a curtain drawing back. Sized by the animating island, it
    /// would reflow every frame and slide in from the sides.
    private var content: some View {
        let target = model.size
        return phaseContent
            .frame(width: target.width - model.shoulderRadius * 2, height: target.height, alignment: .top)
    }

    @ViewBuilder
    private var phaseContent: some View {
        let rest = model.notchSize.height
        let band = model.band
        switch model.phase {
        case .hidden:
            // The bare notch, which opens the tray on a click.
            Color.clear
                .frame(height: rest)
                .contentShape(.rect)
                .onTapGesture { model.openTray() }
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel(L("Show pins"))
        case .badge:
            Badge(model: model)
                .frame(height: rest)
                .contentShape(.rect)
                .onTapGesture { model.openTray() }
                .transition(reduceMotion ? .opacity : .ears)
        case .tray:
            let size = PinTray.contentSize(for: model.trayChrome)
            TrayHost(view: model.trayView, size: size)
                .frame(width: size.width, height: size.height)
                // SwiftUI animates an AppKit view in from the corner of the canvas, so it'd slide
                // in from the side. It's placed at once, and fades in by itself.
                .transaction { $0.animation = nil }
                .transition(.asymmetric(insertion: .identity, removal: .opacity.animation(.easeIn(duration: 0.08))))
        case .armed:
            Ears(model: model)
                .frame(height: rest)
                .transition(reduceMotion ? .opacity : .ears)
        case .near, .targeted:
            VStack(spacing: 0) {
                Color.clear.frame(height: band)
                DropWell(model: model)
                    .padding(.horizontal, 10)
                    .padding(.top, 2)
                    .padding(.bottom, 10)
            }
            .transition(reduceMotion ? .opacity : .contentReveal)
        case .pinned, .alreadyPinned, .failed:
            VStack(spacing: 0) {
                Color.clear.frame(height: band)
                Moment(model: model)
                    .frame(maxHeight: .infinity)
            }
            .transition(reduceMotion ? .opacity : .contentReveal)
        }
    }
}

/// How far content is from arriving: 1 is blurred, faint and a little small.
private struct Reveal: ViewModifier {
    let amount: CGFloat

    func body(content: Content) -> some View {
        content
            .scaleEffect(1 - 0.04 * amount, anchor: .top)
            .blur(radius: 8 * amount)
            .opacity(1 - amount)
    }
}

/// How far the ears have come out from behind the notch: 0 tucked under it, 1 in place.
/// Drawn in toward the notch's centre, soft and faint until they arrive, so they seem to slide
/// out from under it rather than appear.
private struct EarsEmerging: ViewModifier {
    let progress: CGFloat

    func body(content: Content) -> some View {
        content
            .scaleEffect(x: 0.72 + 0.28 * progress, y: 0.86 + 0.14 * progress, anchor: .center)
            .blur(radius: (1 - progress) * 5)
            .opacity(Double(progress))
    }
}

/// The bubble beside Clove's ears, coming out from the notch's side.
private struct BubbleEmerging: ViewModifier {
    let progress: CGFloat

    func body(content: Content) -> some View {
        content
            .scaleEffect(0.5 + 0.5 * progress, anchor: .leading)
            .offset(x: (1 - progress) * -14)
            .blur(radius: (1 - progress) * 4)
            .opacity(Double(progress))
    }
}

private extension AnyTransition {
    /// The ears slide out a beat after the island starts to widen, and draw back in quickly.
    static var ears: AnyTransition {
        .asymmetric(
            insertion: .modifier(active: EarsEmerging(progress: 0), identity: EarsEmerging(progress: 1))
                .animation(.spring(response: 0.42, dampingFraction: 0.82).delay(0.05)),
            removal: .modifier(active: EarsEmerging(progress: 0), identity: EarsEmerging(progress: 1))
                .animation(.easeIn(duration: 0.07))
        )
    }

    static var bubble: AnyTransition {
        .asymmetric(
            insertion: .modifier(active: BubbleEmerging(progress: 0), identity: BubbleEmerging(progress: 1))
                .animation(.spring(response: 0.42, dampingFraction: 0.76).delay(0.04)),
            removal: .modifier(active: BubbleEmerging(progress: 0), identity: BubbleEmerging(progress: 1))
                .animation(.easeIn(duration: 0.14))
        )
    }

    /// Content comes up out of a soft blur as the island opens over it, a touch small and
    /// growing into place from the top; it leaves at once, so it's never squeezed by a shrinking
    /// shape.
    static var contentReveal: AnyTransition {
        .asymmetric(
            insertion: .modifier(active: Reveal(amount: 1), identity: Reveal(amount: 0))
                .animation(.easeOut(duration: 0.26).delay(0.05)),
            removal: .opacity.animation(.easeIn(duration: 0.08))
        )
    }
}

// MARK: - Menu bar

/// The same drop target, hung under the menu bar icon when another app has the notch: a glass
/// pill that drops out of the menu bar as a drag starts, then opens into the well.
private struct MenuBarCard: View {
    let model: NotchDropModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let card = model.cardSize(for: model.phase)
        let shape = RoundedRectangle(cornerRadius: model.cardRadius, style: .continuous)
        let isHidden = model.phase == .hidden
        VStack(spacing: 0) {
            Color.clear.frame(height: model.notchSize.height + NotchDropModel.menuBarGap)
            ZStack {
                GlassShadow(shape: shape, opacity: model.isPanel ? 0.32 : 0.2, radius: 18, y: 8)
                LiquidGlass(shape: shape)
                content
                    .clipShape(shape)
            }
            .frame(width: card.width, height: card.height)
            .opacity(isHidden ? 0 : 1)
            .offset(y: isHidden && !reduceMotion ? -10 : 0)
            .scaleEffect(isHidden && !reduceMotion ? 0.94 : 1, anchor: .top)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .hidden, .armed, .badge, .tray:
            HStack(spacing: 6) {
                EvenIcon("pin.fill", size: 11.5, weight: .semibold)
                    .foregroundStyle(Palette.accent.color)
                    .rotationEffect(.degrees(-18))
                Text("\(model.payload.count)")
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .contentTransition(.numericText())
            }
            .transition(.opacity.animation(.easeOut(duration: 0.12)))
            .accessibilityLabel(L("Drag to the menu bar icon to pin"))
        case .near, .targeted:
            DropWell(model: model)
                .padding(8)
                .transition(.contentReveal)
        case .pinned, .alreadyPinned, .failed:
            Moment(model: model)
                .transition(.blurReplace)
        }
    }
}

// MARK: - Ears

/// Shotput's ears either side of the notch: its icon on the left, a pin and a count on the right.
/// Armed, the count is what's being dragged; at rest, how many pins are waiting, and the pin
/// bounces each time one arrives.
private struct EarsRow: View {
    let model: NotchDropModel
    let count: Int
    var bump = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 0) {
            // As far from the outer edge as the count on the other side.
            AppMark()
                .padding(.leading, 8)
                .frame(width: NotchDropModel.earWidth, alignment: .leading)
            Color.clear
                .frame(width: model.notchSize.width)
            HStack(spacing: 3) {
                EvenIcon("pin.fill", size: 10.5, weight: .semibold)
                    .foregroundStyle(Palette.accent.color)
                    .rotationEffect(.degrees(-18))
                    .symbolEffect(.bounce, value: reduceMotion ? 0 : bump)
                Text("\(count)")
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.94))
                    .contentTransition(.numericText(value: Double(count)))
            }
            .frame(width: NotchDropModel.earWidth)
        }
        .animation(.spring(duration: 0.3, bounce: 0.3), value: count)
    }
}

/// Shotput's app icon, small enough to sit in the menu bar's height beside the notch.
struct AppMark: View {
    /// Set by development tools that run outside the bundle; otherwise the bundle's own icon.
    @MainActor static var image: NSImage?

    var body: some View {
        Image(nsImage: Self.image ?? AppIcon.shared.flatImage(for: AppIcon.shared.style) ?? NSImage(named: "AppIcon") ?? NSApp.applicationIconImage)
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
            .frame(width: 17, height: 17)
            .accessibilityHidden(true)
    }
}

/// The armed notch: Shotput on the left, how many are coming on the right, the notch between.
private struct Ears: View {
    let model: NotchDropModel

    var body: some View {
        EarsRow(model: model, count: model.payload.count)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(L("Drag to the notch to pin"))
    }
}

// MARK: - At rest

/// The notch wearing its pins like a badge. It pops each time one arrives.
private struct Badge: View {
    let model: NotchDropModel

    var body: some View {
        EarsRow(model: model, count: model.total, bump: model.bump)
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(String(format: L("%d pins. Show them"), model.total))
    }
}

/// The pins beside Clove's ears: a dark capsule level with the notch, a pin and how many.
private struct SideBubble: View {
    let model: NotchDropModel
    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: model.openTray) {
            HStack(spacing: 3) {
                EvenIcon("pin.fill", size: 10.5, weight: .semibold)
                    .foregroundStyle(Palette.accent.color)
                    .rotationEffect(.degrees(-18))
                    .symbolEffect(.bounce, value: reduceMotion ? 0 : model.bump)
                Text("\(model.total)")
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.94))
                    .contentTransition(.numericText(value: Double(model.total)))
            }
            .frame(width: NotchDropModel.sideBubbleSize.width, height: NotchDropModel.sideBubbleSize.height)
            .background(Capsule().fill(.black))
            .scaleEffect(isHovered && !reduceMotion ? 1.06 : 1)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(.spring(duration: 0.22, bounce: 0.3), value: isHovered)
        .help(L("Show pins"))
        .accessibilityLabel(String(format: L("%d pins. Show them"), model.total))
    }
}

/// The tray's AppKit content, shown inside the island.
private struct TrayHost: NSViewRepresentable {
    let view: NSView?
    let size: CGSize

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        place(view, in: container)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        guard container.subviews.first !== view else { return }
        place(view, in: container)
    }

    private func place(_ view: NSView?, in container: NSView) {
        container.subviews.forEach { $0.removeFromSuperview() }
        guard let view else { return }
        view.frame = CGRect(origin: .zero, size: size)
        container.addSubview(view)
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        // Comes up as the island opens over it, already in its place.
        view.alphaValue = 0
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.26
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                view.animator().alphaValue = 1
            }
        }
    }
}

// MARK: - Well

/// Where the drag goes: a dashed well with what's being dragged, fanned on the left.
private struct DropWell: View {
    let model: NotchDropModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isTargeted: Bool { model.phase == .targeted }
    private var accent: Color { Palette.accent.color }

    var body: some View {
        let well = RoundedRectangle(cornerRadius: 16, style: .continuous)
        HStack(spacing: 14) {
            FannedIcons(payload: model.payload, isLifted: isTargeted)
                .frame(width: 52, height: 44)

            VStack(alignment: .leading, spacing: 2) {
                Text(isTargeted ? L("Let go to pin") : L("Drop to pin"))
                    .font(.system(size: 13, weight: .semibold))
                    .contentTransition(.opacity)
                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            PinCount(total: model.total)
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(well.fill(isTargeted ? accent.opacity(0.16) : Color.primary.opacity(0.04)))
        .overlay(
            // The dashes close up into a line once letting go would land here.
            well.strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: isTargeted ? [] : [5, 4]))
                .foregroundStyle(isTargeted ? accent.opacity(0.9) : Color.primary.opacity(0.22))
        )
        .scaleEffect(isTargeted && !reduceMotion ? 1.015 : 1)
        .animation(.spring(duration: 0.28, bounce: 0.25), value: isTargeted)
        .accessibilityElement(children: .combine)
    }

    private var subtitle: String {
        let payload = model.payload
        if payload.capture != nil { return L("This screenshot") }
        if payload.count == 1 { return payload.name ?? L("1 item") }
        return String(format: L("%d items"), payload.count)
    }
}

/// Up to three icons in a loose fan, which spreads as the drag comes over the well.
private struct FannedIcons: View {
    let payload: DragPayload
    let isLifted: Bool

    var body: some View {
        let icons = Array(payload.icons.prefix(3))
        ZStack {
            ForEach(Array(icons.enumerated()), id: \.offset) { index, icon in
                let spread = CGFloat(index) - CGFloat(icons.count - 1) / 2
                tile(icon)
                    .rotationEffect(.degrees(Double(spread) * (isLifted ? 12 : 7)))
                    .offset(x: spread * (isLifted ? 9 : 5), y: isLifted ? -2 : 0)
                    .zIndex(Double(icons.count - index))
            }
        }
        .animation(.spring(duration: 0.32, bounce: 0.3), value: isLifted)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func tile(_ icon: NSImage) -> some View {
        if payload.capture != nil {
            // A screenshot shows as itself, framed like a print.
            Image(nsImage: icon)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: 46, height: 32)
                .clipShape(.rect(cornerRadius: 5, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(.white.opacity(0.7), lineWidth: 1.5))
                .shadow(color: .black.opacity(0.3), radius: 4, y: 2)
        } else {
            Image(nsImage: icon)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 40, height: 40)
                .shadow(color: .black.opacity(0.25), radius: 3, y: 1.5)
        }
    }
}

// MARK: - Moment

/// What happened, said once, before the island closes over it: the thing itself with a tick on it,
/// so it's plain what was pinned, and how many pins that makes. A click opens them.
private struct Moment: View {
    let model: NotchDropModel
    @State private var hasLanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var showsPicture: Bool { model.phase != .failed && !model.payload.icons.isEmpty }

    var body: some View {
        HStack(spacing: 14) {
            if showsPicture {
                FannedIcons(payload: model.payload, isLifted: false)
                    .frame(width: 52, height: 44)
                    .overlay(alignment: .bottomTrailing) {
                        mark(size: 18, symbol: 9)
                            .background(Circle().fill(.black).padding(-2))
                            .offset(x: 3, y: 1)
                            .scaleEffect(hasLanded || reduceMotion ? 1 : 0.2)
                            .opacity(hasLanded ? 1 : 0)
                    }
            } else {
                mark(size: 34, symbol: 14)
                    .scaleEffect(hasLanded || reduceMotion ? 1 : 0.6)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            if model.phase != .failed { PinCount(total: model.total) }
        }
        .padding(.leading, showsPicture ? 18 : 16)
        .padding(.trailing, 16)
        // The tick lands a beat after the island has opened, so it's seen landing.
        .onAppear {
            withAnimation(reduceMotion ? .easeOut(duration: 0.16) : .spring(duration: 0.4, bounce: 0.45).delay(0.18)) { hasLanded = true }
        }
        .accessibilityElement(children: .combine)
    }

    private func mark(size: CGFloat, symbol: CGFloat) -> some View {
        EvenIcon(self.symbol, size: symbol, weight: .bold)
            .foregroundStyle(showsPicture ? .black.opacity(0.8) : tint)
            .frame(width: size, height: size)
            .background(tint.opacity(showsPicture ? 1 : 0.16), in: .circle)
    }

    private var symbol: String {
        switch model.phase {
        case .alreadyPinned: "pin.fill"
        case .failed: "exclamationmark"
        default: "checkmark"
        }
    }

    private var tint: Color {
        switch model.phase {
        case .alreadyPinned: Palette.accent.color
        case .failed: .yellow
        default: Color(nsColor: NSColor(hex: 0x5BD99A))
        }
    }

    private var title: String {
        switch model.phase {
        case .pinned(let count): count == 1 ? L("Pinned") : String(format: L("Pinned %d items"), count)
        case .alreadyPinned: L("Already pinned")
        default: L("Couldn’t pin that")
        }
    }

    private var detail: String {
        guard model.phase != .failed else { return L("Only files and pictures can be pinned") }
        if let name = model.payload.name { return name }
        if model.payload.capture != nil { return L("This screenshot") }
        return model.isMenuBar ? L("Click the menu bar icon to see your pins") : L("Click to see your pins")
    }
}

/// How many pins there are, of how many there can be.
private struct PinCount: View {
    let total: Int

    var body: some View {
        HStack(spacing: 3) {
            EvenIcon("pin.fill", size: 9.5, weight: .semibold)
                .rotationEffect(.degrees(-18))
            Text(verbatim: "\(total)/\(PinStore.limit)")
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .contentTransition(.numericText(value: Double(total)))
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .frame(height: 22)
        .background(Color.primary.opacity(0.08), in: .capsule)
        .help(total >= PinStore.limit ? L("The oldest pin makes room") : "")
        .accessibilityElement()
        .accessibilityLabel(String(format: L("%d of %d pins"), total, PinStore.limit))
    }
}
