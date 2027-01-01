import AppKit

/// What the pointer looks like over the canvas: it says what a drag from there would do.
enum CanvasPointer: Equatable {
    case arrow, crosshair, openHand, closedHand, copy, text, width
    /// Resizing by a side or corner: -1, 0 or 1 along each axis, with y pointing down.
    case resize(x: Int, y: Int)

    var cursor: NSCursor {
        switch self {
        case .arrow: .arrow
        case .crosshair: .crosshair
        case .openHand: .openHand
        case .closedHand: .closedHand
        case .copy: .dragCopy
        case .text: .iBeam
        case .width: .columnResize
        case let .resize(x, y):
            switch (x, y) {
            case (0, 0): .arrow
            case (_, 0): .frameResize(position: x < 0 ? .left : .right, directions: .all)
            case (0, _): .frameResize(position: y < 0 ? .top : .bottom, directions: .all)
            case (-1, -1): .frameResize(position: .topLeft, directions: .all)
            case (1, -1): .frameResize(position: .topRight, directions: .all)
            case (-1, _): .frameResize(position: .bottomLeft, directions: .all)
            default: .frameResize(position: .bottomRight, directions: .all)
            }
        }
    }

    /// Resizing from `anchor`, the corner that stays put, with the pointer at `p`.
    static func resize(from anchor: CGPoint, to p: CGPoint) -> CanvasPointer {
        .resize(x: p.x < anchor.x ? -1 : 1, y: p.y < anchor.y ? -1 : 1)
    }
}

/// A side or corner of the crop box: -1, 0, or 1 along each axis.
struct CropHandle: Equatable {
    let x: Int
    let y: Int

    static let all: [CropHandle] = [(-1, -1), (0, -1), (1, -1), (1, 0), (1, 1), (0, 1), (-1, 1), (-1, 0)]
        .map { CropHandle(x: $0.0, y: $0.1) }

    func point(in rect: CGRect) -> CGPoint {
        CGPoint(x: rect.midX + CGFloat(x) * rect.width / 2, y: rect.midY + CGFloat(y) * rect.height / 2)
    }

    /// The handle under `p`. The whole of each side can be grabbed, not only the bar drawn in its
    /// middle, and a corner reaches as far along its sides as its bracket does.
    /// - Parameter unit: One screen point, in the box's coordinates.
    static func at(_ p: CGPoint, in box: CGRect, unit: CGFloat) -> CropHandle? {
        let reach = 10 * unit
        guard box.insetBy(dx: -reach, dy: -reach).contains(p) else { return nil }
        /// Which end of an axis is near. Inside, a small box keeps its middle free for moving.
        func end(_ value: CGFloat, _ low: CGFloat, _ high: CGFloat, within inner: CGFloat) -> Int {
            let inner = min(inner, (high - low) / 3)
            return value <= low + inner ? -1 : value >= high - inner ? 1 : 0
        }
        var x = end(p.x, box.minX, box.maxX, within: reach), y = end(p.y, box.minY, box.maxY, within: reach)
        if x == 0, y == 0 { return nil }
        if x == 0 { x = end(p.x, box.minX, box.maxX, within: 18 * unit) }
        if y == 0 { y = end(p.y, box.minY, box.maxY, within: 18 * unit) }
        return CropHandle(x: x, y: y)
    }
}
