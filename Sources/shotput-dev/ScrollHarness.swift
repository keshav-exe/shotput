import AppKit
import CoreVideo
import ShotputKit

@MainActor
func scrollHarness(to path: String) {
    var failures = 0
    func expect(_ passed: Bool, _ label: String) {
        print("  \(passed ? "ok" : "FAIL")  \(label)")
        if !passed { failures += 1 }
    }

    func run(
        _ name: String, page: ScrollTestPage, steps: [Int], expected: Range<Int>,
        mask: Range<Int>? = nil, limit: Int = 30_000, check: [Int: ScrollStitcher.Update] = [:]
    ) -> CGImage? {
        let stitcher = ScrollStitcher(heightLimit: limit)
        let buffer = page.makeBuffer()
        var updates: [ScrollStitcher.Update] = []
        for (index, step) in steps.enumerated() {
            page.load(step, into: buffer, animating: mask != nil ? index : nil)
            updates.append(stitcher.ingest(buffer))
        }
        for index in check.keys.sorted() {
            expect(updates[index] == check[index], "\(name), frame \(index): \(updates[index])")
        }
        let image = stitcher.image()
        let equal = image.map { page.matches($0, rows: expected, ignoring: mask) } ?? false
        expect(equal, "\(name), \(stitcher.pixelHeight)/\(expected.count + page.top + page.bottom) rows and matching pixels")
        if !equal { print("      updates: \(zip(steps, updates).map { "\($0):\($1)" }.joined(separator: ", "))") }
        return image
    }

    let light = ScrollTestPage(width: 640, viewport: 360, bodyHeight: 1_620, top: 32, bottom: 24)
    _ = run("light page, fixed chrome, idle frames and a small-overlap flick", page: light,
            steps: [0, 0, 1, 6, 33, 63, 118, 385, 438, 480, 721, 842, 1_008, 1_170, 1_316],
            expected: 0..<1_620, check: [0: .advanced, 1: .unchanged, 7: .advanced])

    let dark = ScrollTestPage(width: 640, viewport: 360, bodyHeight: 1_620, dark: true)
    _ = run("dark page, reverse through the captured area and extend both ends", page: dark,
            steps: [344, 292, 167, 42, 0, 74, 255, 481, 722, 652, 511, 670, 875, 1_075, 1_260],
            expected: 0..<1_620)

    _ = run("lost overlap holds the image, then re-locates", page: light,
            steps: [0, 70, 891, 1020, 139, 210, 210, 359, 610],
            expected: 0..<914, check: [2: .lost, 3: .lost, 4: .advanced, 6: .unchanged])

    _ = run("animation and a moving scrollbar", page: light,
            steps: [0, 0, 17, 39, 82, 125, 190, 260, 330, 457, 590, 727, 904, 1_126, 1_316],
            expected: 0..<1_620, mask: 540..<640, check: [1: .unchanged])

    let repeated = ScrollTestPage(width: 563, viewport: 334, bodyHeight: 946, repeated: true)
    _ = run("identical rows and motion reversal", page: repeated,
            steps: [0, 4, 13, 23, 35, 46, 60, 74, 90, 100, 93, 79, 81]
                + Array(stride(from: 93, through: 609, by: 12)) + [612],
            expected: 0..<946)

    let sparse = ScrollTestPage(width: 640, viewport: 360, bodyHeight: 1_330, blank: 385..<635)
    _ = run("long blank region with landmarks on either side", page: sparse,
            steps: [0, 45, 160, 220, 290, 316, 344, 384, 410, 450, 488, 558, 785, 970],
            expected: 0..<1_330)

    _ = run("elastic overscroll at both edges", page: dark,
            steps: [0, -7, -21, -50, -9, 0, 57, 116, 260, 490, 709, 915, 1_082, 1_260, 1_267, 1_296, 1_260],
            expected: 0..<1_620)

    _ = run("pixel height cap, including fixed bars", page: light, steps: [0, 97, 199, 322, 448],
            expected: 0..<664, limit: 720, check: [4: .limit])
    _ = run("height cap while prepending", page: dark, steps: [800, 702, 530, 380],
            expected: 520..<1_160, limit: 640, check: [3: .limit])

    _ = run("height cap while prepending with fixed chrome", page: light, steps: [800, 702, 530, 380],
            expected: 520..<1_104, limit: 640, check: [3: .limit])

    // Lists light up the row under the pointer, so a different row changes in every frame.
    let list = ScrollTestPage(width: 640, viewport: 800, bodyHeight: 1_620, top: 32, bottom: 24)
    let hovering = ScrollStitcher()
    let hoverBuffer = list.makeBuffer()
    var hoverUpdates: [ScrollStitcher.Update] = []
    for offset in [0, 20, 45, 80, 130, 190, 260, 335, 420, 510, 600] {
        list.load(offset, into: hoverBuffer)
        list.highlightRow(at: 400, offset: offset, in: hoverBuffer)
        hoverUpdates.append(hovering.ingest(hoverBuffer))
    }
    expect(hoverUpdates.allSatisfy { $0 == .advanced }, "a highlighted row under the pointer doesn't stop the join: \(hoverUpdates)")
    expect(hovering.pixelHeight == 800 + 600, "and the height is right, \(hovering.pixelHeight)")

    // Real frames are dithered, so even a still screen never gives the same pixels twice.
    // The noise is the same on every run: a check that only sometimes fails hides what it found.
    for seed in UInt64(1)...6 {
        for (name, page) in [("light", light), ("dark", dark), ("repeating", repeated)] { dithered(name, page, seed) }
    }
    func dithered(_ name: String, _ page: ScrollTestPage, _ seed: UInt64) {
        var noise = seed &* 0x9E37_79B9_7F4A_7C15
        let noisy = ScrollStitcher()
        let noisyBuffer = page.makeBuffer()
        let last = page.top + page.bodyHeight + page.bottom - page.viewport
        var offsets = [0, 0, 1, 2, 4]
        while let offset = offsets.last, offset < last { offsets.append(min(offset + (page.bodyHeight < 1_000 ? 13 : 61), last)) }
        var updates: [ScrollStitcher.Update] = []
        for offset in offsets {
            page.load(offset, into: noisyBuffer)
            page.dither(noisyBuffer, noise: &noise)
            updates.append(noisy.ingest(noisyBuffer))
        }
        expect(!updates.contains(.lost) && updates[1] == .unchanged, "\(name) page with dithered frames \(seed) keeps its place")
        for (offset, update) in zip(offsets, updates) where update == .lost { print("      lost at \(offset)") }
        expect(noisy.image().map { page.matches($0, rows: 0..<page.bodyHeight, tolerance: 2) } == true,
               "and joins every row, \(noisy.pixelHeight) of \(page.top + page.bodyHeight + page.bottom)")
    }

    let cgStitcher = ScrollStitcher()
    for offset in [0, 73, 189] {
        if let crop = dark.image.cropping(to: CGRect(x: 0, y: offset, width: dark.width, height: dark.viewport)) {
            cgStitcher.ingest(crop)
        }
    }
    expect(cgStitcher.image().map { dark.matches($0, rows: 0..<549) } == true, "CGImage input keeps pixel order and colour")

    // Unoptimised frames take a hundred times as long and say nothing about speed, so take fewer.
    #if DEBUG
    let step = 505
    #else
    let step = 43
    #endif
    let retina = ScrollTestPage(width: 2_400, viewport: 1_600, bodyHeight: 5_600, top: 96, bottom: 48)
    let buffer = retina.makeBuffer()
    let benchmark = ScrollStitcher()
    let steps = [0, 0, 7, 22, 27, 62] + Array(stride(from: 100, through: 4_140, by: step)) + [4_144, 4_144]
    var times: [Double] = []
    for offset in steps {
        retina.load(offset, into: buffer)
        let start = DispatchTime.now().uptimeNanoseconds
        benchmark.ingest(buffer)
        times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
    }
    let sorted = times.sorted()
    let average = times.reduce(0, +) / Double(times.count)
    print(String(format: "  2400×1600 BGRA, %d frames: %.2f ms mean, %.2f ms median, %.2f ms p95, %.2f ms max",
                 times.count, average, sorted[times.count / 2], sorted[times.count * 95 / 100], sorted.last ?? 0))
    let image = benchmark.image()
    expect(image.map { retina.matches($0, rows: 0..<5_600) } == true, "Retina result matches the source page pixel for pixel")
    if let image { write(image, scale: 2, to: path) }
    if failures > 0 { exit(1) }
    print("all checks passed")
}

private struct ScrollTestPage {
    let width: Int
    let viewport: Int
    let bodyHeight: Int
    let top: Int
    let bottom: Int
    let dark: Bool
    let image: CGImage
    private let bytes: Data

    init(width: Int, viewport: Int, bodyHeight: Int, top: Int = 0, bottom: Int = 0, dark: Bool = false,
         repeated: Bool = false, blank: Range<Int>? = nil) {
        self.width = width
        self.viewport = viewport
        self.bodyHeight = bodyHeight
        self.top = top
        self.bottom = bottom
        self.dark = dark
        let height = top + bodyHeight + bottom
        let stride = width * 4
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: stride,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        )!
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        context.setShouldAntialias(false)

        func fill(_ hex: UInt, _ x: Int, _ y: Int, _ w: Int, _ h: Int) {
            context.setFillColor(rgb(hex))
            context.fill(CGRect(x: x, y: y, width: w, height: h))
        }

        let background: UInt = dark ? 0x171920 : 0xF8F9FC
        let ink: UInt = dark ? 0xD1DAEC : 0x374660
        let muted: UInt = dark ? 0x66748F : 0x8794A8
        let accent: [UInt] = dark ? [0x5D9EED, 0x6FCEA0, 0xE98F71] : [0x2B64B9, 0x19866F, 0xAD5D37]
        fill(background, 0, 0, width, height)

        let step = repeated ? 38 : 58
        for (index, y) in Swift.stride(from: 0, to: bodyHeight, by: step).enumerated() {
            let seed = repeated ? 0 : index
            let position = top + y
            let inset = width / 14
            let tone = accent[(seed / 5) % accent.count]
            let rowShade: UInt = dark ? (seed % 2 == 0 ? 0x242B37 : 0x2D3746) : (seed % 2 == 0 ? 0xE8EEF8 : 0xEDF5F0)
            fill(rowShade, inset, position + 1, width - 2 * inset, step - 2)
            fill(tone, inset + width / 48, position + 5, width / 9, step - 12)
            fill(ink, width / 4, position + 8 + seed % 7, width / 6 + seed * 13 % (width / 4), 5)
            for block in 0..<4 {
                let x = width / 4 + block * (width / 8)
                let line = width / 13 + (seed * (block + 7)) % (width / 24)
                fill(muted, x, position + 22 + (seed + block) % 6, line, 3)
            }
            if !repeated {
                fill(tone, width / 4, position + 37 + seed % 7, width / 2 - (seed * 37) % (width / 3), 9)
            }
        }
        if let blank { fill(background, 0, top + blank.lowerBound, width, blank.count) }
        if top > 0 {
            fill(0x1D2A43, 0, 0, width, top)
            fill(0xDFE9F9, width / 8, top / 4, width / 3, max(1, top / 5))
            fill(0x568EF0, width * 2 / 3, top / 4, width / 5, max(1, top / 2))
            fill(0x65738D, 0, top - 2, width, 2)
        }
        if bottom > 0 {
            fill(0x253450, 0, top + bodyHeight, width, bottom)
            fill(0x809BC6, 0, top + bodyHeight, width, 2)
            fill(0xE1E8F6, width / 3, height - bottom / 2, width / 3, max(1, bottom / 6))
        }
        image = context.makeImage()!
        bytes = Data(bytes: context.data!, count: stride * height)
    }

    func makeBuffer() -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferBytesPerRowAlignmentKey: 64] as CFDictionary
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, viewport, kCVPixelFormatType_32BGRA, attributes, &buffer)
        precondition(status == kCVReturnSuccess)
        return buffer!
    }

    func load(_ offset: Int, into buffer: CVPixelBuffer, animating frame: Int? = nil) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = CVPixelBufferGetBaseAddress(buffer)!
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        bytes.withUnsafeBytes { bytes in
            for y in 0..<viewport {
                let target = base + y * stride
                let source: Int
                if y < top {
                    source = y
                } else if y >= viewport - bottom {
                    source = top + bodyHeight + y - (viewport - bottom)
                } else {
                    source = offset + y
                }
                if source >= top && source < top + bodyHeight || y < top || y >= viewport - bottom {
                    target.copyMemory(from: bytes.baseAddress! + source * width * 4, byteCount: width * 4)
                } else {
                    let elastic: UInt32 = dark ? 0xFF171920 : 0xFFF8F9FC
                    target.assumingMemoryBound(to: UInt32.self).update(repeating: elastic, count: width)
                }
                if let frame {
                    let row = target.assumingMemoryBound(to: UInt32.self)
                    if (top + 8..<top + 84).contains(y) {
                        (row + width - 100).update(repeating: 0xFF35_0060 | UInt32(frame * 23 % 255) << 8, count: 36)
                    }
                    if (52 + frame * 5..<132 + frame * 5).contains(y) {
                        (row + width - 13).update(repeating: 0xFF63_6973, count: 9)
                    }
                }
            }
        }
    }

    /// Up to two steps either way in every channel, as ScreenCaptureKit's frames have.
    func dither(_ buffer: CVPixelBuffer, noise: inout UInt64) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let count = CVPixelBufferGetBytesPerRow(buffer) * viewport
        let pixels = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        for index in 0..<count where index % 4 != 3 {
            noise ^= noise << 13
            noise ^= noise >> 7
            noise ^= noise << 17
            pixels[index] = UInt8(min(max(Int(pixels[index]) + Int(noise % 5) - 2, 0), 255))
        }
    }

    /// Tints the whole list row at one height in the viewport, as a hover state does.
    func highlightRow(at y: Int, offset: Int, in buffer: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let first = (offset + y - top) / 58 * 58 + top - offset
        for row in max(top, first)..<min(viewport - bottom, first + 58) {
            let pixels = (CVPixelBufferGetBaseAddress(buffer)! + row * stride).assumingMemoryBound(to: UInt32.self)
            for x in 0..<width { pixels[x] = pixels[x] &- 0x0008_0808 }
        }
    }

    func matches(_ result: CGImage, rows: Range<Int>, ignoring: Range<Int>? = nil, tolerance: Int = 0) -> Bool {
        guard result.width == width, result.height == top + rows.count + bottom,
              let data = result.dataProvider?.data, let actual = CFDataGetBytePtr(data) else { return false }
        return bytes.withUnsafeBytes { source in
            for y in 0..<result.height {
                let sourceY: Int
                if y < top {
                    sourceY = y
                } else if y >= result.height - bottom {
                    sourceY = top + bodyHeight + y - result.height + bottom
                } else {
                    sourceY = y + rows.lowerBound
                }
                let expected = source.baseAddress! + sourceY * width * 4
                let row = UnsafeRawPointer(actual + y * result.bytesPerRow)
                if tolerance > 0 {
                    for byte in 0..<width * 4 {
                        let got = Int(row.load(fromByteOffset: byte, as: UInt8.self)), want = Int(expected.load(fromByteOffset: byte, as: UInt8.self))
                        if abs(got - want) > tolerance {
                            print("      row \(y) is \(got), not \(want)")
                            return false
                        }
                    }
                    continue
                }
                let left = ignoring?.lowerBound ?? width
                if memcmp(row, expected, left * 4) != 0 {
                    print("      first pixel mismatch at output row \(y), source row \(sourceY)")
                    return false
                }
                if let ignoring, memcmp(row + ignoring.upperBound * 4, expected + ignoring.upperBound * 4,
                                        (width - ignoring.upperBound) * 4) != 0 { return false }
            }
            return true
        }
    }
}
