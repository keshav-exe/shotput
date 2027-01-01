import CoreGraphics
import CoreVideo
import Foundation
import simd

/// BGRA pixels in top-to-bottom row order. A frame borrows its pixels until ingestion returns.
struct ScrollPixels {
    static let bitmapInfo = CGBitmapInfo.byteOrder32Little.union(
        CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue)
    )
    static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

    let base: UnsafeRawPointer
    let width: Int
    let height: Int
    let stride: Int

    func row(_ y: Int) -> UnsafeRawPointer {
        base + y * stride
    }
}

/// Owns either a few rows of the document or the pixels handed to a CGImage.
final class ScrollPixelStorage {
    let bytes: UnsafeMutableRawPointer
    let size: Int

    init(bytes size: Int) {
        self.size = size
        bytes = .allocate(byteCount: size, alignment: 64)
    }

    deinit { bytes.deallocate() }

    func image(width: Int, height: Int) -> CGImage? {
        let owner = Unmanaged.passRetained(self)
        guard let provider = CGDataProvider(dataInfo: owner.toOpaque(), data: bytes, size: size, releaseData: { owner, _, _ in
            if let owner { Unmanaged<ScrollPixelStorage>.fromOpaque(owner).release() }
        }) else {
            owner.release()
            return nil
        }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: ScrollPixels.sRGB, bitmapInfo: ScrollPixels.bitmapInfo, provider: provider,
            decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }
}

/// Stores each covered row once, in slabs so short scrolls don't create thousands of allocations.
struct ScrollStrips {
    private static let rowsPerSlab = 32
    private var slabs: [Int: ScrollPixelStorage] = [:]
    let width: Int
    private var rowBytes: Int { width * 4 }

    private func address(_ row: Int) -> (slab: Int, row: Int) {
        let index = (row >= 0 ? row : row - Self.rowsPerSlab + 1) / Self.rowsPerSlab
        return (index, row - index * Self.rowsPerSlab)
    }

    mutating func copy(_ rows: Range<Int>, from frame: ScrollPixels, origin: Int) {
        var y = rows.lowerBound
        while y < rows.upperBound {
            let (index, row) = address(y)
            let count = min(Self.rowsPerSlab - row, rows.upperBound - y)
            let slab = slabs[index] ?? ScrollPixelStorage(bytes: Self.rowsPerSlab * rowBytes)
            slabs[index] = slab
            let destination = slab.bytes + row * rowBytes
            if frame.stride == rowBytes {
                destination.copyMemory(from: frame.row(y - origin), byteCount: count * rowBytes)
            } else {
                for offset in 0..<count {
                    (destination + offset * rowBytes).copyMemory(from: frame.row(y - origin + offset), byteCount: rowBytes)
                }
            }
            y += count
        }
    }

    /// Verify independent, full-width pixel runs, allowing a few columns to contain animation.
    func confirms(_ overlap: Range<Int>, against frame: ScrollPixels, origin: Int) -> Bool {
        let left = min(8, width / 16)
        let right = width - min(56, width / 12)
        let bands = min(24, right - left)
        let samples = min(96, overlap.count)
        var misses = [UInt32](repeating: 0, count: samples)
        for sample in 0..<samples {
            let y = overlap.lowerBound + (2 * sample + 1) * overlap.count / (2 * samples)
            guard let source = row(y) else { return false }
            let candidate = frame.row(y - origin)
            for band in 0..<bands {
                let start = left + (right - left) * band / bands
                let end = left + (right - left) * (band + 1) / bands
                if Self.differs(source + start * 4, candidate + start * 4, pixels: end - start) {
                    misses[sample] |= 1 << UInt32(band)
                }
            }
        }
        let changed = Self.highlighted(misses, bands: bands)
        let kept = samples - changed.count
        let mismatches = (0..<bands).map { band in
            misses.indices.reduce(0) { $0 + (!changed.contains($1) && misses[$1] & (1 << UInt32(band)) != 0 ? 1 : 0) }
        }
        let stable = max(1, bands - bands / 8)
        let error = mismatches.sorted().prefix(stable).reduce(0, +)
        return error * 100 <= kept * stable * 3
    }

    /// Whether a run of pixels differs by more than the noise macOS dithers into every frame as it
    /// converts from the display's colours. No two frames of a still screen are ever identical.
    private static func differs(_ a: UnsafeRawPointer, _ b: UnsafeRawPointer, pixels: Int) -> Bool {
        let tolerance = SIMD16<UInt8>(repeating: 6)
        var x = 0
        while x + 4 <= pixels {
            let first = a.loadUnaligned(fromByteOffset: x * 4, as: SIMD16<UInt8>.self)
            let second = b.loadUnaligned(fromByteOffset: x * 4, as: SIMD16<UInt8>.self)
            if any((pointwiseMax(first, second) &- pointwiseMin(first, second)) .> tolerance) { return true }
            x += 4
        }
        return false
    }

    /// Lists light up the row under the pointer, so between two frames one row goes dark and
    /// another lights: at most two solid blocks. A wrong join misses all over instead, so any
    /// more than two blocks, or too much of the page, excuses nothing.
    private static func highlighted(_ misses: [UInt32], bands: Int) -> Set<Int> {
        var blocks: [ClosedRange<Int>] = []
        for (sample, missed) in misses.enumerated() where missed.nonzeroBitCount * 2 > bands {
            if let last = blocks.last, sample - last.upperBound <= 2 {
                blocks[blocks.count - 1] = last.lowerBound...sample
            } else {
                blocks.append(sample...sample)
            }
        }
        let covered = blocks.reduce(0) { $0 + $1.count }
        guard blocks.count <= 2, covered * 100 <= misses.count * 40 else { return [] }
        return Set(blocks.joined())
    }

    func row(_ y: Int) -> UnsafeRawPointer? {
        let (index, row) = address(y)
        return slabs[index].map { UnsafeRawPointer($0.bytes + row * rowBytes) }
    }
}
