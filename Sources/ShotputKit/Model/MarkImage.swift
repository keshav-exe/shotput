import AppKit
import ImageIO

/// Pixels for an added image mark. A class so undo snapshots and copies share one CGImage
/// instead of cloning the bitmap. Codable writes PNG, so the pasteboard can carry the mark.
public final class MarkImage: Codable, Equatable {
    public let cgImage: CGImage
    /// Point size at 1x. The mark's rect is independent, so this is only the source aspect.
    public let pixelSize: CGSize

    public init(_ image: CGImage) {
        cgImage = image
        pixelSize = CGSize(width: image.width, height: image.height)
    }

    public static func == (lhs: MarkImage, rhs: MarkImage) -> Bool {
        lhs === rhs || lhs.cgImage === rhs.cgImage
    }

    enum CodingKeys: String, CodingKey { case png }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        guard let data = ImageCoding.pngData(cgImage, scale: 1) else {
            throw EncodingError.invalidValue(cgImage, .init(codingPath: encoder.codingPath, debugDescription: "PNG encode failed"))
        }
        try container.encode(data, forKey: .png)
    }

    public required init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let data = try container.decode(Data.self, forKey: .png)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw DecodingError.dataCorruptedError(forKey: .png, in: container, debugDescription: "PNG decode failed")
        }
        cgImage = image
        pixelSize = CGSize(width: image.width, height: image.height)
    }

    /// The picture turned and mirrored the way `t` turns the screenshot, so what's in it stays
    /// where it was, under whatever covers it.
    func turned(by t: CGAffineTransform) -> MarkImage {
        guard let image = ImageOps.turned(cgImage, by: t), image !== cgImage else { return self }
        return MarkImage(image)
    }

    /// Caps a huge photo so one drop cannot pin hundreds of megabytes. 4096 on the long side
    /// is still sharper than the editor usually shows.
    static func prepared(_ image: CGImage, maxSide: Int = 4096) -> MarkImage {
        let side = max(image.width, image.height)
        guard side > maxSide else { return MarkImage(image) }
        let scale = CGFloat(maxSide) / CGFloat(side)
        let width = max(1, Int((CGFloat(image.width) * scale).rounded()))
        let height = max(1, Int((CGFloat(image.height) * scale).rounded()))
        return MarkImage(ImageOps.resampled(image, width: width, height: height) ?? image)
    }

    static func load(url: URL) -> MarkImage? {
        guard let image = ImageCoding.load(url) else { return nil }
        return prepared(image)
    }

    static func load(pasteboard: NSPasteboard) -> MarkImage? {
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] {
            for url in urls {
                if let image = load(url: url) { return image }
            }
        }
        if let image = NSImage(pasteboard: pasteboard)?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            return prepared(image)
        }
        return nil
    }
}
