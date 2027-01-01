import CoreGraphics
import CoreVideo
import Foundation

/// Joins manually scrolled viewports at native pixel resolution. Use from one queue.
public final class ScrollStitcher {
    public enum Update: Equatable {
        case unchanged
        case advanced
        case lost
        case limit
    }

    private let heightLimit: Int
    private var limit = 0
    private var strips: ScrollStrips?
    private var reference: ScrollFeatures?
    private var location = 0
    private var firstRow = 0
    private var endRow = 0
    private var motion = 0
    private var top = 0
    private var bottom = 0
    private var stopped = false
    /// Blank rows showing past the end. Overscroll until the page rests there, and then its margin.
    private var margin = 0

    public var pixelHeight: Int { endRow + margin - firstRow }

    public init(heightLimit: Int = 30_000) {
        self.heightLimit = max(1, heightLimit)
    }

    @discardableResult
    public func ingest(_ buffer: CVPixelBuffer) -> Update {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return .lost }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return .lost }
        return ingest(ScrollPixels(
            base: base, width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer),
            stride: CVPixelBufferGetBytesPerRow(buffer)
        ))
    }

    @discardableResult
    public func ingest(_ image: CGImage) -> Update {
        guard let context = CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: ScrollPixels.sRGB, bitmapInfo: ScrollPixels.bitmapInfo.rawValue
        ), let bytes = context.data else { return .lost }
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return ingest(ScrollPixels(base: bytes, width: image.width, height: image.height, stride: context.bytesPerRow))
    }

    private func ingest(_ pixels: ScrollPixels) -> Update {
        guard !stopped else { return .limit }
        guard strips?.width ?? pixels.width == pixels.width,
              reference?.height ?? pixels.height == pixels.height else { return .lost }

        let frame = ScrollFeatures(pixels)
        guard let reference else {
            strips = ScrollStrips(width: pixels.width)
            // Keep both the export allocation and the retained strips bounded on wide displays.
            limit = min(heightLimit, max(pixels.height, 256 * 1024 * 1024 / (pixels.width * 4)))
            endRow = min(limit, pixels.height)
            strips?.copy(0..<endRow, from: pixels, origin: 0)
            self.reference = frame
            stopped = pixelHeight >= limit
            return stopped ? .limit : .advanced
        }

        margin = 0
        if reference.detail == frame.detail {
            motion = 0
            return .unchanged
        }

        let stationary = frame.stationaryEdges(against: reference)
        guard let offset = frame.offset(from: reference, predicting: motion, top: top, bottom: bottom, stationary: stationary) else {
            return .lost
        }
        guard offset != 0 else {
            motion = 0
            return .unchanged
        }

        let origin = location + offset
        let oldHeight = pixelHeight
        let edges = frame.fixedEdges(against: reference, offset: offset, stationary: stationary)
        // Coincidentally identical body rows can make a band look larger, never smaller.
        let newTop = Self.refine(top, with: edges.top)
        let newBottom = Self.refine(bottom, with: edges.bottom)
        let end = origin + frame.height
        let overlapStart = max(firstRow, max(location, origin)) + newTop
        let overlapEnd = min(endRow, min(location + frame.height, end)) - newBottom
        guard overlapStart < overlapEnd,
              strips?.confirms(overlapStart..<overlapEnd, against: pixels, origin: origin) == true else { return .lost }

        // A solid, newly exposed edge may be elastic overscroll. Wait for a real landmark.
        if origin < firstRow, !frame.hasDetail(in: newTop..<(firstRow - origin + newTop)) { return .unchanged }
        if end > endRow, !frame.hasDetail(in: (endRow - origin - newBottom)..<(frame.height - newBottom)) {
            // A fixed footer would be written over, so only without one.
            if newBottom == 0 {
                let blank = min(end - endRow, limit - pixelHeight)
                strips?.copy(endRow..<(endRow + blank), from: pixels, origin: origin)
                margin = blank
            }
            return .unchanged
        }
        top = newTop
        bottom = newBottom

        if origin < firstRow {
            let next = max(origin, firstRow - (limit - pixelHeight))
            // Replace the old header with body rows and keep the header at the new outer edge.
            if next > origin, top > 0 {
                strips?.copy(next..<(next + top), from: pixels, origin: next)
            }
            let start = next == origin ? next : next + top
            strips?.copy(start..<(firstRow + top), from: pixels, origin: origin)
            firstRow = next
        }
        if end > endRow {
            let next = min(end, endRow + limit - pixelHeight)
            let stop = next == end ? next : next - bottom
            strips?.copy((endRow - bottom)..<stop, from: pixels, origin: origin)
            if next < end, bottom > 0 {
                strips?.copy((next - bottom)..<next, from: pixels, origin: origin - (end - next))
            }
            endRow = next
        }

        location = origin
        motion = offset
        self.reference = frame
        stopped = pixelHeight >= limit
        if stopped { return .limit }
        return pixelHeight > oldHeight ? .advanced : .unchanged
    }

    /// Composes the final image once, from the recorded strips.
    public func image() -> CGImage? {
        guard let strips, pixelHeight > 0 else { return nil }
        let stride = strips.width * 4
        let output = ScrollPixelStorage(bytes: pixelHeight * stride)
        for y in 0..<pixelHeight {
            guard let source = strips.row(firstRow + y) else { return nil }
            (output.bytes + y * stride).copyMemory(from: source, byteCount: stride)
        }
        return output.image(width: strips.width, height: pixelHeight)
    }

    /// Samples the same strips directly, without composing a full-sized preview.
    func thumbnail() -> CGImage? {
        guard let strips, pixelHeight > 0 else { return nil }
        let scale = min(1, 128 / Double(max(strips.width, pixelHeight)))
        let width = max(1, Int(Double(strips.width) * scale))
        let height = max(1, Int(Double(pixelHeight) * scale))
        let output = ScrollPixelStorage(bytes: width * height * 4)
        let target = output.bytes.bindMemory(to: UInt32.self, capacity: width * height)
        for y in 0..<height {
            guard let source = strips.row(firstRow + (2 * y + 1) * pixelHeight / (2 * height)) else { return nil }
            for x in 0..<width {
                let column = (2 * x + 1) * strips.width / (2 * width)
                target[y * width + x] = source.load(fromByteOffset: column * 4, as: UInt32.self)
            }
        }
        return output.image(width: width, height: height)
    }

    private static func refine(_ current: Int, with observed: Int) -> Int {
        if current == 0 { return observed }
        return observed > 0 ? min(current, observed) : current
    }
}
