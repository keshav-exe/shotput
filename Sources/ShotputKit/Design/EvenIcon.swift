import SwiftUI

/// A symbol sized and centered by what it draws. Symbols at one font size come out wider, taller,
/// or off to a side of each other, which shows when they stand in a row. These all look as big as
/// their neighbors, and sit in the middle of a square.
struct EvenIcon: View {
    let name: String
    /// How big the drawing looks: the side of a square with the same area.
    let size: CGFloat
    var weight: Font.Weight = .medium

    init(_ name: String, size: CGFloat, weight: Font.Weight = .medium) {
        self.name = name
        self.size = size
        self.weight = weight
    }

    init(_ icon: Icon, size: CGFloat, weight: Font.Weight = .medium) {
        self.init(icon.rawValue, size: size, weight: weight)
    }

    /// Long symbols stop here, so they don't outgrow the rest.
    static let longest: CGFloat = 1.2

    var body: some View {
        let (ink, fontSize, weight) = fitted
        Image(systemName: name)
            .font(.system(size: fontSize, weight: weight))
            .fixedSize()
            .offset(x: -ink.offset.width * fontSize, y: -ink.offset.height * fontSize)
            .frame(width: size * Self.longest, height: size * Self.longest)
    }
}

extension EvenIcon {
    /// A big symbol gets a smaller font, and thinner lines with it: one weight up evens them out.
    var fitted: (ink: SymbolInk, fontSize: CGFloat, weight: Font.Weight) {
        let ink = SymbolInk.of(name, weight: weight)
        let fontSize = ink.fontSize(looking: size, longest: size * Self.longest)
        guard weight == .medium, fontSize < size * 0.9 else { return (ink, fontSize, weight) }
        let heavier = SymbolInk.of(name, weight: .semibold)
        return (heavier, heavier.fontSize(looking: size, longest: size * Self.longest), .semibold)
    }

    /// Measures the icons over previews and pins while nothing is happening, a few at a time, so
    /// the first one pointed at doesn't wait for it.
    static func prepare() {
        let icons = PreviewAction.allCases.map { EvenIcon($0.icon, size: 1) }
            + ["checkmark", "checkmark.circle", "trash", "pin.slash"].map { EvenIcon($0, size: 1) }
            + (["viewfinder", "macwindow", "text.viewfinder", "pin.fill"] + PinStore.Pin.Kind.allCases.map(\.symbol)).map { EvenIcon($0, size: 1, weight: .semibold) }
            + ["xmark", "checkmark"].map { EvenIcon($0, size: 1, weight: .bold) }
        Task { @MainActor in
            for icon in icons {
                _ = icon.fitted
                try? await Task.sleep(for: .milliseconds(30))
            }
        }
    }
}

/// What a symbol draws, for a font size of 1: how big it is, and how far its middle is from the
/// middle of the space it's given.
@MainActor
struct SymbolInk {
    var size = CGSize(width: 1, height: 1)
    var offset = CGSize.zero

    func fontSize(looking size: CGFloat, longest: CGFloat) -> CGFloat {
        min(size / (self.size.width * self.size.height).squareRoot(), longest / max(self.size.width, self.size.height))
    }

    private struct Key: Hashable {
        let name: String
        let weight: Font.Weight
    }

    private static var known: [Key: SymbolInk] = [:]

    /// Drawn and measured once, then remembered.
    static func of(_ name: String, weight: Font.Weight) -> SymbolInk {
        let key = Key(name: name, weight: weight)
        if let ink = known[key] { return ink }
        let fontSize: CGFloat = 80
        let side: CGFloat = 200
        var ink = SymbolInk()
        if let bounds = bounds(of: Image(systemName: name).font(.system(size: fontSize, weight: weight)).fixedSize(), side: side) {
            ink.size = CGSize(width: bounds.width / fontSize, height: bounds.height / fontSize)
            ink.offset = CGSize(width: (bounds.midX - side / 2) / fontSize, height: (bounds.midY - side / 2) / fontSize)
        }
        known[key] = ink
        return ink
    }

    /// Where a view draws within a square it's centered in, top-left origin.
    static func bounds(of view: some View, side: CGFloat, scale: CGFloat = 1) -> CGRect? {
        let renderer = ImageRenderer(content: view.foregroundStyle(.black).frame(width: side, height: side))
        renderer.scale = scale
        guard let image = renderer.cgImage else { return nil }
        let width = image.width, height = image.height
        var alpha = [UInt8](repeating: 0, count: width * height)
        let drawn = alpha.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue
            ) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        var minX = width, maxX = -1, minY = height, maxY = -1
        for y in 0 ..< height {
            for x in 0 ..< width where alpha[y * width + x] > 100 {
                minX = min(minX, x)
                maxX = max(maxX, x)
                minY = min(minY, y)
                maxY = y
            }
        }
        guard maxX >= 0 else { return nil }
        return CGRect(
            x: CGFloat(minX) / scale, y: CGFloat(minY) / scale,
            width: CGFloat(maxX - minX + 1) / scale, height: CGFloat(maxY - minY + 1) / scale
        )
    }
}
