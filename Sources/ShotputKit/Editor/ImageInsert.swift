import AppKit
import UniformTypeIdentifiers

/// Places added pictures on the canvas: beside an edge when dropped there, otherwise under the pointer.
enum ImageInsert {
    enum Edge { case left, right, top, bottom }

    /// How close to an edge a drop has to be to snap beside the screenshot, in points.
    static let edgeReach: CGFloat = 28

    static func edge(near point: CGPoint, image: CGRect) -> Edge? {
        let dLeft = abs(point.x - image.minX)
        let dRight = abs(point.x - image.maxX)
        let dTop = abs(point.y - image.minY)
        let dBottom = abs(point.y - image.maxY)
        let nearest = min(dLeft, dRight, dTop, dBottom)
        guard nearest <= edgeReach else { return nil }
        if nearest == dLeft { return .left }
        if nearest == dRight { return .right }
        if nearest == dTop { return .top }
        return .bottom
    }

    /// Flush beside `edge`, scaled so the shared side matches the screenshot.
    static func beside(_ picture: MarkImage, edge: Edge, image: CGRect) -> CGRect {
        let aspect = picture.pixelSize.width / max(picture.pixelSize.height, 1)
        // A thin strip matched side to side would be enormous, so it stays shorter than the edge.
        let longest: CGFloat = 6
        switch edge {
        case .left, .right:
            let height = image.height * min(1, longest / max(aspect, 0.001))
            let width = height * aspect
            let x = edge == .left ? image.minX - width : image.maxX
            return CGRect(x: x, y: image.minY, width: width, height: height)
        case .top, .bottom:
            let width = image.width * min(1, longest * aspect)
            let height = width / max(aspect, 0.001)
            let y = edge == .top ? image.minY - height : image.maxY
            return CGRect(x: image.minX, y: y, width: width, height: height)
        }
    }

    /// A free placement: natural size in points, capped so it fits on the screenshot.
    static func placed(_ picture: MarkImage, at point: CGPoint, image: CGRect, scale: CGFloat) -> CGRect {
        var size = CGSize(width: picture.pixelSize.width / max(scale, 1), height: picture.pixelSize.height / max(scale, 1))
        let maxW = max(image.width * 0.6, 80)
        let maxH = max(image.height * 0.6, 80)
        let fit = min(1, maxW / max(size.width, 1), maxH / max(size.height, 1))
        size = CGSize(width: size.width * fit, height: size.height * fit)
        return CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height)
    }

    /// Whether there is a picture to take, without reading it. Asked on every move of a drag.
    static func hasPictures(_ pasteboard: NSPasteboard) -> Bool {
        let imageFiles: [NSPasteboard.ReadingOptionKey: Any] = [
            .urlReadingFileURLsOnly: true, .urlReadingContentsConformToTypes: [UTType.image.identifier],
        ]
        return pasteboard.canReadObject(forClasses: [NSURL.self], options: imageFiles)
            || pasteboard.availableType(from: [.png, .tiff]) != nil
    }

    static func pictures(from pasteboard: NSPasteboard) -> [MarkImage] {
        // A copied file also carries its icon, which isn't the picture anyone means.
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            return pictures(from: urls)
        }
        return MarkImage.load(pasteboard: pasteboard).map { [$0] } ?? []
    }

    /// Reads the pictures, with files decoded off the main thread: a few large photos take a while.
    @MainActor
    static func load(from pasteboard: NSPasteboard, then insert: @escaping @MainActor ([MarkImage]) -> Void) {
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            load(urls, then: insert)
        } else {
            insert(pictures(from: pasteboard))
        }
    }

    @MainActor
    static func load(_ urls: [URL], then insert: @escaping @MainActor ([MarkImage]) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let pictures = pictures(from: urls)
            DispatchQueue.main.async { MainActor.assumeIsolated { insert(pictures) } }
        }
    }

    static func pictures(from urls: [URL]) -> [MarkImage] {
        urls.compactMap { MarkImage.load(url: $0) }
    }
}
