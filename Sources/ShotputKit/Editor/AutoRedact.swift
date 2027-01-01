import AppKit
import Vision

/// Turns OCR lines into redact boxes. Coordinates are image points, top-left origin.
enum AutoRedact {
    struct Hit {
        var rect: CGRect
        var kind: SecretFinder.Kind
    }

    /// Reads the image and finds its secrets. Slow, so call it off the main thread.
    /// - Parameter geometry: How the editor has turned the screenshot. Mirrored text can't be read,
    ///   so a turned image is read a second time the way it started. Pictures added since are upright
    ///   only as they are now, which is why both are read.
    static func find(in image: CGImage, size: CGSize, geometry: CGAffineTransform) -> [Hit] {
        var found = hits(in: TextRecognizer.recognizeLinesSync(image), imageSize: size)
        let back = geometry.inverted()
        if let upright = ImageOps.turned(image, by: back), upright !== image {
            let swaps = abs(back.b) > abs(back.a)
            let uprightSize = swaps ? CGSize(width: size.height, height: size.width) : size
            let turn = ImageOps.turn(geometry, size: uprightSize)
            found += hits(in: TextRecognizer.recognizeLinesSync(upright), imageSize: uprightSize)
                .map { Hit(rect: $0.rect.applying(turn).standardized, kind: $0.kind) }
        }
        return merged(found)
    }

    /// Maps SecretFinder ranges through Vision's substring boxes, then pads them a little.
    static func hits(in lines: [TextRecognizer.Line], imageSize: CGSize, pad: CGFloat = 3) -> [Hit] {
        var hits: [Hit] = []
        let found = SecretFinder.matches(inLines: lines.map(\.text))
        for (line, matches) in zip(lines, found) {
            let text = line.text
            let ns = text as NSString
            for match in matches {
                guard let rect = box(for: match.range, in: line, text: text, ns: ns, imageSize: imageSize) else { continue }
                hits.append(Hit(rect: padded(rect, pad: pad, imageSize: imageSize), kind: match.kind))
            }
        }
        return merged(hits)
    }

    /// Image-point rect for a UTF-16 range on a recognised line.
    static func box(
        for range: NSRange, in line: TextRecognizer.Line, text: String, ns: NSString, imageSize: CGSize
    ) -> CGRect? {
        guard range.location != NSNotFound, range.length > 0,
              range.location + range.length <= ns.length,
              let swiftRange = Range(range, in: text) else { return fallback(line, imageSize: imageSize) }
        let sliced = slice(line, range: range, length: ns.length, imageSize: imageSize)
        if let observation = try? line.candidate.boundingBox(for: swiftRange) {
            let box = imageRect(observation.boundingBox, imageSize: imageSize)
            let lineBox = fallback(line, imageSize: imageSize)
            // A substring box that is almost the whole line is Vision giving up: keep the value.
            if range.length < ns.length - 1, box.width > lineBox.width * 0.85 {
                return sliced
            }
            return box
        }
        // Vision sometimes refuses a substring box. Slice the line box by character index
        // so an assignment still covers the value, not the label.
        return sliced
    }

    /// Vision is normalised with a bottom-left origin. The editor is points, top-left.
    static func imageRect(_ box: CGRect, imageSize: CGSize) -> CGRect {
        CGRect(
            x: box.minX * imageSize.width,
            y: (1 - box.maxY) * imageSize.height,
            width: box.width * imageSize.width,
            height: box.height * imageSize.height
        )
    }

    static func padded(_ rect: CGRect, pad: CGFloat, imageSize: CGSize) -> CGRect {
        let bounds = CGRect(origin: .zero, size: imageSize)
        return rect.insetBy(dx: -pad, dy: -pad).intersection(bounds)
    }

    /// Skip a hit that already sits under a redact mark, so a second run adds nothing.
    static func uncovered(_ hits: [Hit], existing: [Annotation]) -> [Hit] {
        let covers = existing.compactMap { annotation -> CGRect? in
            // Pixels and a smooth blur can be read back, so they don't count as a cover here.
            guard case let .redact(rect) = annotation.kind,
                  [.blackout, .blurSecure].contains(annotation.style.redaction) else { return nil }
            return rect.insetBy(dx: -0.5, dy: -0.5)
        }
        return hits.filter { hit in !covers.contains { $0.contains(hit.rect) } }
    }

    static func marks(from hits: [Hit], style: MarkStyle) -> [Annotation] {
        var style = style
        // Secrets never get pixelation: that can be reversed from a screenshot.
        if style.redaction != .blackout, style.redaction != .blurSecure {
            style.redaction = .blackout
        }
        style.shadow = false
        return hits.map { Annotation(kind: .redact($0.rect), style: style) }
    }

    private static func fallback(_ line: TextRecognizer.Line, imageSize: CGSize) -> CGRect {
        imageRect(line.observation.boundingBox, imageSize: imageSize)
    }

    private static func slice(_ line: TextRecognizer.Line, range: NSRange, length: Int, imageSize: CGSize) -> CGRect {
        let full = fallback(line, imageSize: imageSize)
        guard length > 0 else { return full }
        // Letters differ in width, so this is a guess. Two letters over at each end: covering part
        // of a label is harmless, and leaving part of a secret isn't.
        let start = CGFloat(max(0, range.location - 2)) / CGFloat(length)
        let end = CGFloat(min(length, range.location + range.length + 2)) / CGFloat(length)
        return CGRect(x: full.minX + full.width * start, y: full.minY, width: full.width * (end - start), height: full.height)
    }

    /// Nearby boxes on the same secret become one cover.
    private static func merged(_ hits: [Hit]) -> [Hit] {
        var remaining = hits
        var result: [Hit] = []
        while let first = remaining.first {
            remaining.removeFirst()
            var rect = first.rect
            var i = 0
            while i < remaining.count {
                if remaining[i].rect.insetBy(dx: -4, dy: -4).intersects(rect) {
                    rect = rect.union(remaining[i].rect)
                    remaining.remove(at: i)
                } else {
                    i += 1
                }
            }
            result.append(Hit(rect: rect, kind: first.kind))
        }
        return result
    }
}
