import SwiftUI

/// Thick black glass, for everything that floats over other apps: the island,
/// the bars, the history strip and the notes. The same glass Clove uses. Dark enough to read on a
/// white page, clear enough to see what's moving behind it. The edge is
/// macOS's own: the black thins towards the rim, so the glass there bends
/// what's behind it, and no border is drawn.
///
/// It's drawn once and holds still, so it costs nothing while it's up.
struct LiquidGlass<Outline: Shape>: View {
    let shape: Outline
    /// 0 is clear, 1 is tinted: the same way round as the system's slider.
    var tint: Double = 0.25
    /// Where the pane starts and ends in its own frame, for an outline that
    /// fills only part of it.
    var height: CGFloat?
    /// The camera housing, at the top centre. Only it is black; the black
    /// melts into the glass around it.
    var camera: CGSize?

    var body: some View {
        GeometryReader { proxy in
            let full = max(proxy.size.height, 1)
            let end = UnitPoint(x: 0.5, y: min(1, (height ?? full) / full))
            ZStack {
                Color.clear.glassEffect(.regular, in: shape)
                shape.fill(LinearGradient(
                    colors: [.black.opacity(0.66 + tint * 0.28), .black.opacity(0.54 + tint * 0.34)],
                    startPoint: .top, endPoint: end
                ))
                .mask { body(of: shape) }
                if let camera {
                    housing(camera).clipShape(shape)
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func housing(_ camera: CGSize) -> some View {
        ZStack(alignment: .top) {
            // Three ever wider, ever fainter pools, so there's no edge to see.
            pool(camera, spread: 74, blur: 34, opacity: 0.35)
            pool(camera, spread: 34, blur: 18, opacity: 0.7)
            pool(camera, spread: 8, blur: 6, opacity: 1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func pool(_ camera: CGSize, spread: CGFloat, blur: CGFloat, opacity: Double) -> some View {
        // Starts above the screen, so the blur never thins it at the top.
        RoundedRectangle(cornerRadius: 12 + spread / 2, style: .continuous)
            .fill(.black.opacity(opacity))
            .frame(width: camera.width + spread, height: camera.height * 2 + spread / 2)
            .blur(radius: blur)
            .offset(y: -camera.height)
    }

    /// Everything but the rim, which clears in two soft steps: a wide one for
    /// the thickness, a tight one where light bends the most.
    private func body(of shape: Outline) -> some View {
        ZStack {
            shape.fill(.black)
            shape.stroke(.black.opacity(0.45), lineWidth: 16)
                .blur(radius: 7)
                .blendMode(.destinationOut)
            shape.stroke(.black.opacity(0.5), lineWidth: 4)
                .blur(radius: 1.5)
                .blendMode(.destinationOut)
        }
        .compositingGroup()
    }
}

extension View {
    /// Puts a view on a pane of the black glass, dark in either theme.
    func liquidGlass(radius: CGFloat, tint: Double = 0.25) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return background { LiquidGlass(shape: shape, tint: tint) }
            .clipShape(shape)
            .environment(\.colorScheme, .dark)
    }
}

/// A drop shadow on a layer of its own, with the shape's inside cut out. A `.shadow` on the glass
/// itself renders the glass offscreen, which screen recordings capture as a solid black box.
struct GlassShadow<Outline: Shape>: View {
    let shape: Outline
    let opacity: Double
    let radius: CGFloat
    let y: CGFloat

    var body: some View {
        shape
            .fill(.black)
            .shadow(color: .black.opacity(opacity), radius: radius, y: y)
            .mask {
                Rectangle()
                    .padding(-(radius * 2 + y))
                    .overlay { shape.blendMode(.destinationOut) }
                    .compositingGroup()
            }
            .allowsHitTesting(false)
    }
}

/// A bare control that shows a soft fill on hover and gives a touch when pressed.
struct QuietButtonStyle: ButtonStyle {
    var shape = AnyShape(Capsule())
    /// The fill at rest, for controls that should read as buttons before they're pointed at.
    var rest: Double = 0

    func makeBody(configuration: Configuration) -> some View {
        QuietButton(configuration: configuration, shape: shape, rest: rest)
    }

    private struct QuietButton: View {
        let configuration: Configuration
        let shape: AnyShape
        let rest: Double
        @State private var hovered = false
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            configuration.label
                .contentShape(shape)
                .background(shape.fill(.primary.opacity(configuration.isPressed ? rest + 0.14 : hovered && isEnabled ? rest + 0.08 : rest)))
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.96 : 1)
                .opacity(isEnabled ? 1 : 0.4)
                .animation(configuration.isPressed ? .easeOut(duration: 0.06) : .spring(duration: 0.26, bounce: 0.3), value: configuration.isPressed)
                .animation(.easeOut(duration: 0.12), value: hovered)
                .onHover { hovered = $0 }
        }
    }
}
