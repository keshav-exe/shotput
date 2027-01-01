import CoreGraphics
import CoreText
import Foundation
import ImageIO
import ShotputKit
import UniformTypeIdentifiers

func captureBenchmark() {
    let options: [(String, Int?, Double?)] = [
        ("Shotput", nil, nil),
        ("ImageIO default", nil, nil),
        ("none", Int(IMAGEIO_PNG_FILTER_NONE), nil),
        ("sub", Int(IMAGEIO_PNG_FILTER_SUB), nil),
        ("up", Int(IMAGEIO_PNG_FILTER_UP), nil),
        ("average", Int(IMAGEIO_PNG_FILTER_AVG), nil),
        ("Paeth", Int(IMAGEIO_PNG_FILTER_PAETH), nil),
        ("sub + up", Int(IMAGEIO_PNG_FILTER_SUB | IMAGEIO_PNG_FILTER_UP), nil),
        ("sub + up + Paeth", Int(IMAGEIO_PNG_FILTER_SUB | IMAGEIO_PNG_FILTER_UP | IMAGEIO_PNG_FILTER_PAETH), nil),
        ("all filters", Int(IMAGEIO_PNG_FILTER_NONE | IMAGEIO_PNG_FILTER_SUB | IMAGEIO_PNG_FILTER_UP | IMAGEIO_PNG_FILTER_AVG | IMAGEIO_PNG_FILTER_PAETH), nil),
        ("quality 0", nil, 0),
    ]
    #if DEBUG
    print("Debug build")
    #else
    print("Release build")
    #endif
    let fixtures = [("Editor", 0), ("Desktop", 800), ("Image window", 2_304), ("Transparent window", 800)]
    for (name, noiseWidth) in fixtures {
        let transparent = name == "Transparent window"
        let image = benchmarkScreenshot(noiseWidth: noiseWidth, transparent: transparent)
        let baseline = benchmarkPNG(image, filter: nil, quality: nil)
        let source = CGImageSourceCreateWithData(baseline as CFData, nil)!
        let metadata = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)! as NSDictionary
        let reference = benchmarkPixels(image)
        print("\n\(name), \(image.width) × \(image.height)")
        let cases = transparent ? options.filter { ["Shotput", "ImageIO default", "sub", "sub + up"].contains($0.0) } : options
        for (label, filter, quality) in cases {
            autoreleasepool {
                var times: [Double] = []
                var data = Data()
                for _ in 0..<3 {
                    let start = DispatchTime.now().uptimeNanoseconds
                    data = label == "Shotput"
                        ? ImageCoding.pngData(image, scale: 2)!
                        : benchmarkPNG(image, filter: filter, quality: quality)
                    times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
                }
                let source = CGImageSourceCreateWithData(data as CFData, nil)!
                let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)! as NSDictionary
                for key in [kCGImagePropertyDPIWidth, kCGImagePropertyDPIHeight] {
                    precondition(abs((properties[key] as! Double) - 144) < 0.1)
                }
                precondition(properties[kCGImagePropertyProfileName] as? String == metadata[kCGImagePropertyProfileName] as? String)
                let decoded = CGImageSourceCreateImageAtIndex(source, 0, nil)!
                precondition(decoded.colorSpace?.name == image.colorSpace?.name)
                precondition(benchmarkPixels(decoded) == reference, "\(label) changed pixels")
                print("\(label)\t\(String(format: "%.1f ms", times.sorted()[1]))\t\(data.count) bytes")
            }
        }
    }
}

private func benchmarkPNG(_ image: CGImage, filter: Int?, quality: Double?) -> Data {
    let data = NSMutableData()
    let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
    var properties: [CFString: Any] = [kCGImagePropertyDPIWidth: 144, kCGImagePropertyDPIHeight: 144]
    if let filter {
        properties[kCGImagePropertyPNGDictionary] = [kCGImagePropertyPNGCompressionFilter: filter]
    }
    if let quality { properties[kCGImageDestinationLossyCompressionQuality] = quality }
    CGImageDestinationAddImage(destination, image, properties as CFDictionary)
    precondition(CGImageDestinationFinalize(destination))
    return data as Data
}

private func benchmarkPixels(_ image: CGImage) -> Data {
    let context = CGContext(
        data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
        space: image.colorSpace!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return Data(bytes: context.data!, count: context.bytesPerRow * context.height)
}

private func benchmarkScreenshot(noiseWidth: Int, transparent: Bool = false) -> CGImage {
    let width = 5120
    let height = 2880
    let space = CGColorSpace(name: noiseWidth > 800 ? CGColorSpace.displayP3 : CGColorSpace.sRGB)!
    let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: space, bitmapInfo: (transparent ? CGImageAlphaInfo.premultipliedLast : .noneSkipLast).rawValue
    )!
    let bounds = CGRect(x: 0, y: 0, width: width, height: height)
    let window = bounds.insetBy(dx: 210, dy: 170)
    let wallpaper = CGGradient(colorsSpace: space, colors: [rgb(0x273652), rgb(0x869CB8), rgb(0xCDB4BB)] as CFArray, locations: nil)!
    if transparent {
        context.addPath(CGPath(roundedRect: window, cornerWidth: 36, cornerHeight: 36, transform: nil))
        context.clip()
    } else {
        context.drawLinearGradient(wallpaper, start: .zero, end: CGPoint(x: width, y: height), options: [])
    }
    context.setFillColor(rgb(0xF9F9FB))
    context.fill(window)
    context.setFillColor(rgb(0xE5E8EF))
    context.fill(CGRect(x: window.minX, y: window.minY, width: 552, height: window.height))
    context.fill(CGRect(x: window.minX, y: window.maxY - 104, width: window.width, height: 104))
    context.textMatrix = .identity
    let font = CTFontCreateWithName("Menlo" as CFString, 28, nil)
    let attributes = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: rgb(0x2B3A59)] as CFDictionary
    for row in 0..<52 {
        let text = "\(row + 1)    func captureWindow(options: ScreenshotOptions) async throws -> Capture { // row \(row)"
        let line = CTLineCreateWithAttributedString(CFAttributedStringCreate(nil, text as CFString, attributes))
        context.textPosition = CGPoint(x: 828, y: 2_528 - row * 44)
        CTLineDraw(line, context)
    }
    if noiseWidth > 0 {
        let patch = CGRect(x: width - noiseWidth - 360, y: 360, width: noiseWidth, height: 1_820)
        context.saveGState()
        context.clip(to: patch)
        let gradient = CGGradient(colorsSpace: space, colors: [rgb(0x294559), rgb(0xE29A71), rgb(0x799C83)] as CFArray, locations: nil)!
        context.drawLinearGradient(gradient, start: patch.origin, end: CGPoint(x: patch.maxX, y: patch.maxY), options: [])
        context.restoreGState()
        var state: UInt32 = 42
        let pixels = context.data!.assumingMemoryBound(to: UInt8.self)
        for y in (height - Int(patch.maxY))..<(height - Int(patch.minY)) {
            for x in Int(patch.minX)..<Int(patch.maxX) {
                state = state &* 1_664_525 &+ 1_013_904_223
                let noise = Int(state >> 28) - 8
                let offset = y * context.bytesPerRow + x * 4
                for channel in 0..<3 {
                    pixels[offset + channel] = UInt8(clamping: Int(pixels[offset + channel]) + noise)
                }
            }
        }
    }
    return context.makeImage()!
}
