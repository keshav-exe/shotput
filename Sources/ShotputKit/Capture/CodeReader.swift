import CoreGraphics
import Foundation
import Vision

/// Reads QR codes and barcodes in an image, on this Mac.
public enum CodeReader {
    /// What the codes say, when a code is what the image is mostly of. A page of text that
    /// happens to have a small code in it is still wanted for its text.
    public static func payload(in image: CGImage) -> String? {
        let request = VNDetectBarcodesRequest()
        try? VNImageRequestHandler(cgImage: image).perform([request])
        let codes = (request.results ?? []).filter { $0.payloadStringValue?.isEmpty == false }
        let share = codes.map { $0.boundingBox.width * $0.boundingBox.height }.reduce(0, +)
        guard share >= 0.08 else { return nil }
        var seen = Set<String>()
        // Top to bottom, as they'd be read. The same code is often found twice.
        return codes.sorted { $0.boundingBox.midY > $1.boundingBox.midY }
            .compactMap(\.payloadStringValue)
            .filter { seen.insert($0).inserted }
            .joined(separator: "\n")
    }
}
