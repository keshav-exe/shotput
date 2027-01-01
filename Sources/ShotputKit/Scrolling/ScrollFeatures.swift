import Foundation
import simd

/// Luminance samples across each row. Offsets are found by comparing them, never by hashing: the
/// dither in real frames changes the lowest bits of every pixel.
struct ScrollFeatures {
    typealias EdgeBands = (top: Int, bottom: Int)
    let detail: [SIMD32<UInt8>]
    var height: Int { detail.count }

    init(_ pixels: ScrollPixels) {
        // Keep overlay scrollbars and window edges out of the match.
        let right = pixels.width - min(56, pixels.width / 12)
        let left = min(8, pixels.width / 16)
        let columns = (0..<32).map { left + (4 * $0 + 3) * (right - left) / 128 }
        var detail = [SIMD32<UInt8>](repeating: .zero, count: pixels.height)
        columns.withUnsafeBufferPointer { columns in
            for y in 0..<pixels.height {
                let row = pixels.row(y)
                var verification = SIMD32<UInt8>.zero
                for lane in 0..<32 {
                    verification[lane] = luminance(row.load(fromByteOffset: 4 * columns[lane], as: UInt32.self))
                }
                detail[y] = verification
            }
        }
        self.detail = detail
    }

    func stationaryEdges(against previous: Self) -> EdgeBands {
        let maximum = height / 3
        var top = 0
        var bottom = 0
        while top < maximum, similar(detail[top], previous.detail[top]) { top += 1 }
        while bottom < maximum, similar(detail[height - 1 - bottom], previous.detail[height - 1 - bottom]) {
            bottom += 1
        }
        return (top, bottom)
    }

    func fixedEdges(against previous: Self, offset: Int, stationary: EdgeBands) -> EdgeBands {
        func distinguished(_ rows: Range<Int>) -> Bool {
            var witnesses = 0
            for y in rows {
                if y + offset >= 0, y + offset < height, !similar(detail[y], previous.detail[y + offset]) {
                    witnesses += 1
                } else if y - offset >= 0, y - offset < height, !similar(detail[y - offset], previous.detail[y]) {
                    witnesses += 1
                }
                if witnesses >= 3 { return true }
            }
            return false
        }
        let top = stationary.top
        let bottom = stationary.bottom
        return (
            top < height / 3 && distinguished(0..<top) ? top : 0,
            bottom < height / 3 && distinguished((height - bottom)..<height) ? bottom : 0
        )
    }

    func hasDetail(in rows: Range<Int>) -> Bool {
        guard !rows.isEmpty else { return false }
        let baseline = detail[rows.lowerBound][0]
        for y in rows {
            let samples = detail[y]
            if samples.max() - samples.min() > 5 || abs(Int(samples[0]) - Int(baseline)) > 5 {
                return true
            }
        }
        return false
    }

    func offset(from previous: Self, predicting motion: Int, top: Int, bottom: Int, stationary: EdgeBands) -> Int? {
        let minimum = min(96, max(8, height / 16))
        // The stationary bands can also be plain background. Use them to verify a candidate
        // only if enough overlap remains, and confirm them separately before trimming pixels.
        let likelyTop = max(top, stationary.top)
        let likelyBottom = max(bottom, stationary.bottom)
        var candidates = Set([0, -1, 1, -2, 2, motion - 2, motion - 1, motion, motion + 1, motion + 2])
        for delta in likelyOffsets(
            against: previous, predicting: motion, top: likelyTop, end: height - likelyBottom, minimum: minimum
        ) {
            candidates.formUnion([delta - 1, delta, delta + 1])
        }

        var best: Match?
        var zero: Match?
        let lower = likelyTop
        let upper = height - likelyBottom
        for delta in candidates.sorted(by: {
            let first = preference($0, motion)
            let second = preference($1, motion)
            return first == second ? $0 < $1 : first < second
        }) {
            let useLikely = upper - lower - abs(delta) >= minimum
            let match = score(
                against: previous, delta: delta, top: useLikely ? lower : top,
                end: useLikely ? upper : height - bottom, minimum: minimum
            )
            guard let match else { continue }
            if delta == 0 { zero = match }
            guard delta == 0 || (match.evidence >= 8 && match.error <= 3.2) else { continue }
            if let current = best {
                // Equally good repeats should follow the last motion, with a bias towards a short move.
                if match.error < current.error - 0.12
                    || (abs(match.error - current.error) <= 0.12
                        && preference(delta, motion) < preference(current.delta, motion)) {
                    best = match
                }
            } else {
                best = match
            }
        }
        guard let best else { return nil }
        if best.delta == 0 { return best.error <= 1.8 ? 0 : nil }
        // A small animated patch should not turn into motion when the rest of the page is still.
        if let zero, zero.error <= 0.32, best.error >= zero.error - 0.12 { return 0 }
        return refined(best.delta, against: previous, top: likelyTop, end: height - likelyBottom, minimum: minimum)
    }

    /// Settles the last row or two. Repeats are judged loosely, but a neighbouring row is never a
    /// repeat, so here the closest match wins on every row there is.
    private func refined(_ delta: Int, against previous: Self, top: Int, end: Int, minimum: Int) -> Int {
        var best = (delta: delta, error: Double.infinity)
        for candidate in [delta, delta - 1, delta + 1, delta - 2, delta + 2, delta - 3, delta + 3] {
            guard let match = score(against: previous, delta: candidate, top: top, end: end, minimum: minimum, limit: 600),
                  match.error < best.error else { continue }
            best = (candidate, match.error)
        }
        return best.delta
    }

    private struct Match {
        var delta: Int
        var error: Double
        var evidence: Int
    }

    private func score(against previous: Self, delta: Int, top: Int, end: Int, minimum: Int, limit: Int = 112) -> Match? {
        let start = max(top, top - delta)
        let stop = min(end, end - delta)
        let overlap = stop - start
        guard overlap >= minimum else { return nil }

        let count = min(limit, overlap)
        var error = 0
        var evidence = 0
        for sample in 0..<count {
            let y = start + (2 * sample + 1) * overlap / (2 * count)
            let lhs = detail[y]
            let rhs = previous.detail[y + delta]
            let difference = distance(lhs, rhs)
            let clipped = pointwiseMin(difference, SIMD32(repeating: 24))
            error += Int(SIMD16<UInt16>(truncatingIfNeeded: clipped.lowHalf).wrappedSum())
            error += Int(SIMD16<UInt16>(truncatingIfNeeded: clipped.highHalf).wrappedSum())

            let next = min(y + 2, stop - 1)
            let texture = distance(lhs, detail[next])
            let agrees = (difference .< 7) .& (texture .> 5)
            evidence += Int(SIMD32<UInt8>.zero.replacing(with: 1, where: agrees).wrappedSum())
        }
        return Match(delta: delta, error: Double(error) / Double(32 * count), evidence: evidence)
    }

    /// Every offset, tried on a few rows each, best first. Repeating rows tie, and there the one
    /// nearest the last motion wins.
    private func likelyOffsets(against previous: Self, predicting motion: Int, top: Int, end: Int, minimum: Int) -> [Int] {
        let reach = end - top - minimum
        guard reach > 0 else { return [] }
        let samples = 40
        var ranked: [(delta: Int, error: Int)] = []
        ranked.reserveCapacity(2 * reach + 1)
        detail.withUnsafeBytes { detail in
            previous.detail.withUnsafeBytes { old in
                let new = detail.bindMemory(to: UInt8.self).baseAddress!, old = old.bindMemory(to: UInt8.self).baseAddress!
                for delta in -reach...reach {
                    let start = max(top, top - delta)
                    let overlap = min(end, end - delta) - start
                    var total: Int32 = 0
                    for sample in 0..<samples {
                        let y = start + (2 * sample + 1) * overlap / (2 * samples)
                        // Plain bytes: the compiler turns this into one vector subtraction.
                        let a = new + y * 32, b = old + (y + delta) * 32
                        for lane in 0..<32 { total &+= min(abs(Int32(a[lane]) &- Int32(b[lane])), 24) }
                    }
                    // Coarse steps, so dither can't pick between equal repeats.
                    ranked.append((delta, Int(total) / (samples * 8)))
                }
            }
        }
        ranked.sort {
            $0.error == $1.error ? preference($0.delta, motion) < preference($1.delta, motion) : $0.error < $1.error
        }
        return ranked.prefix(10).map(\.delta)
    }
}

private func luminance(_ color: UInt32) -> UInt8 {
    let b = color & 255
    let g = (color >> 8) & 255
    let r = (color >> 16) & 255
    return UInt8((r * 77 + g * 150 + b * 29) >> 8)
}

private func preference(_ offset: Int, _ prediction: Int) -> Int {
    abs(offset - prediction) * 2 + abs(offset)
}

private func distance(_ a: SIMD32<UInt8>, _ b: SIMD32<UInt8>) -> SIMD32<UInt8> {
    pointwiseMax(a, b) &- pointwiseMin(a, b)
}

/// The same row twice, give or take dither.
private func similar(_ a: SIMD32<UInt8>, _ b: SIMD32<UInt8>) -> Bool {
    SIMD32<UInt8>.zero.replacing(with: 1, where: distance(a, b) .> 4).wrappedSum() <= 2
}
