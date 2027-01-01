import AppKit

/// The area, window, and screen switch at the foot of the selection. Plain layers, like the rest
/// of the overlay: it is there in the overlay's first frame and costs nothing while you drag.
@MainActor
final class SelectionModeBar {
    let layer = CALayer()
    private(set) var frame = CGRect.zero

    private let segments: [(mode: SelectionOverlay.Mode, back: CALayer, frame: CGRect)]
    private var hovered: SelectionOverlay.Mode?
    private var selected: SelectionOverlay.Mode?

    private static let height: CGFloat = 40
    private static let inset: CGFloat = 4

    /// - Parameters:
    ///   - visibleFrame: The part of the display clear of the menu bar and Dock.
    init(in visibleFrame: CGRect, scale: CGFloat) {
        let font = NSFont.systemFont(ofSize: 12, weight: .medium)
        func text(_ string: String, alpha: CGFloat) -> CATextLayer {
            let layer = CATextLayer()
            layer.string = string
            layer.font = font
            layer.fontSize = font.pointSize
            layer.foregroundColor = NSColor.white.withAlphaComponent(alpha).cgColor
            layer.contentsScale = scale
            layer.bounds.size = CGSize(width: ceil((string as NSString).size(withAttributes: [.font: font]).width), height: 16)
            layer.anchorPoint = .zero
            return layer
        }

        var built: [(mode: SelectionOverlay.Mode, back: CALayer, frame: CGRect)] = []
        var x = Self.inset
        let rowHeight = Self.height - Self.inset * 2
        for (index, mode) in SelectionOverlay.Mode.allCases.enumerated() {
            let title = text(mode.title, alpha: 1), key = text("\(index + 1)", alpha: 0.5)
            let icon = CALayer()
            icon.contents = Self.glyph(mode.icon, scale: scale)
            icon.contentsGravity = .center
            icon.contentsScale = scale

            let width = 12 + 18 + 6 + title.bounds.width + 7 + key.bounds.width + 12
            let back = CALayer()
            back.frame = CGRect(x: x, y: Self.inset, width: width, height: rowHeight)
            back.cornerRadius = rowHeight / 2
            icon.frame = CGRect(x: 12, y: (rowHeight - 18) / 2, width: 18, height: 18)
            title.position = CGPoint(x: 36, y: (rowHeight - 16) / 2)
            key.position = CGPoint(x: 36 + title.bounds.width + 7, y: (rowHeight - 16) / 2)
            [icon, title, key].forEach(back.addSublayer)
            layer.addSublayer(back)
            built.append((mode, back, back.frame))
            x += width + 2
        }
        segments = built

        let size = CGSize(width: x - 2 + Self.inset, height: Self.height)
        frame = CGRect(x: (visibleFrame.midX - size.width / 2).rounded(), y: visibleFrame.minY + 28, width: size.width, height: size.height)
        layer.frame = frame
        layer.backgroundColor = NSColor(hex: 0x191917, alpha: 0.88).cgColor
        layer.cornerRadius = Self.height / 2
        layer.borderWidth = 1
        layer.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
        layer.shadowColor = NSColor.black.cgColor
        layer.shadowOpacity = 0.3
        layer.shadowRadius = 12
        layer.shadowOffset = CGSize(width: 0, height: -3)
        layer.shadowPath = CGPath(
            roundedRect: layer.bounds, cornerWidth: Self.height / 2, cornerHeight: Self.height / 2, transform: nil
        )
        layer.isHidden = true
    }

    var isVisible: Bool { !layer.isHidden }

    func contains(_ point: CGPoint) -> Bool { isVisible && frame.contains(point) }

    /// The mode under a point in the overlay's coordinates.
    func mode(at point: CGPoint) -> SelectionOverlay.Mode? {
        guard contains(point) else { return nil }
        let x = point.x - frame.minX
        return segments.first { x >= $0.frame.minX - 1 && x <= $0.frame.maxX + 1 }?.mode
    }

    func update(selected: SelectionOverlay.Mode, hovered: SelectionOverlay.Mode?) {
        guard selected != self.selected || hovered != self.hovered else { return }
        self.selected = selected
        self.hovered = hovered
        for segment in segments {
            let alpha: CGFloat = segment.mode == selected ? 0.22 : segment.mode == hovered ? 0.1 : 0
            segment.back.backgroundColor = NSColor.white.withAlphaComponent(alpha).cgColor
        }
    }

    /// The symbol in white, drawn at the display's own density.
    private static func glyph(_ icon: Icon, scale: CGFloat) -> CGImage? {
        let symbol = icon.image(size: 13, weight: .medium)
        // Tinted by hand: a palette colour would fill in the parts an outlined symbol leaves open.
        let image = NSImage(size: symbol.size, flipped: false) { rect in
            symbol.draw(in: rect)
            NSColor.white.set()
            rect.fill(using: .sourceAtop)
            return true
        }
        var rect = CGRect(origin: .zero, size: image.size)
        return image.cgImage(forProposedRect: &rect, context: nil, hints: [.ctm: AffineTransform(scale: scale)])
    }
}
