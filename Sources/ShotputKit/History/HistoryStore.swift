import AppKit
import ImageIO
import UniformTypeIdentifiers
import Vision

/// One capture kept in history. The PNG and a small thumbnail live beside the index.
struct HistoryRecord: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    var date: Date
    var appName: String?
    var pixelWidth: Int
    var pixelHeight: Int
    var scale: CGFloat
    var text: String?
    var bytes: Int
    /// Bumped on every rewrite so OCR and editors can drop a stale result.
    var revision: Int

    var pointSize: CGSize {
        CGSize(width: CGFloat(pixelWidth) / max(scale, 1), height: CGFloat(pixelHeight) / max(scale, 1))
    }

    init(
        id: UUID, date: Date, appName: String?, pixelWidth: Int, pixelHeight: Int,
        scale: CGFloat, text: String?, bytes: Int, revision: Int = 0
    ) {
        self.id = id
        self.date = date
        self.appName = appName
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.scale = scale
        self.text = text
        self.bytes = bytes
        self.revision = revision
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        date = try c.decode(Date.self, forKey: .date)
        appName = try c.decodeIfPresent(String.self, forKey: .appName)
        pixelWidth = try c.decode(Int.self, forKey: .pixelWidth)
        pixelHeight = try c.decode(Int.self, forKey: .pixelHeight)
        scale = try c.decode(CGFloat.self, forKey: .scale)
        text = try c.decodeIfPresent(String.self, forKey: .text)
        bytes = try c.decode(Int.self, forKey: .bytes)
        revision = try c.decodeIfPresent(Int.self, forKey: .revision) ?? 0
    }
}

/// Disk for capture history: PNG, thumbnail, and one index. All file work stays on `queue`.
final class HistoryStore: @unchecked Sendable {
    static let countLimit = 200
    static let byteLimit = 1_000_000_000
    static let thumbnailPixels = 480

    let queue = DispatchQueue(label: "app.shotput.history", qos: .utility)
    /// OCR never shares the store queue: Return and copy must not wait on Vision.
    let ocrQueue = DispatchQueue(label: "app.shotput.history.ocr", qos: .background)
    private(set) var directory: URL
    private var records: [HistoryRecord] = []
    /// Bumped on clear and when history is turned off, so a delayed write cannot land afterwards.
    private var generationValue = 0
    private let generationLock = NSLock()
    /// Ids already written by flush, so the delayed callback does not write them again.
    private var settled: Set<UUID> = []
    /// Caps can be lowered in tests so prune-by-bytes does not need a gigabyte of files.
    var countLimit = HistoryStore.countLimit
    var byteLimit = HistoryStore.byteLimit
    /// Tests force the next write to fail so the privacy path can be checked.
    var failNextWrite = false

    init(directory: URL) {
        self.directory = directory
    }

    var generation: Int {
        generationLock.lock()
        defer { generationLock.unlock() }
        return generationValue
    }

    var indexURL: URL { directory.appendingPathComponent("index.json") }

    func pngURL(for id: UUID) -> URL { directory.appendingPathComponent("\(id.uuidString).png") }
    func thumbURL(for id: UUID) -> URL { directory.appendingPathComponent("\(id.uuidString).jpg") }

    func setDirectory(_ url: URL) {
        directory = url
        records = []
    }

    /// Loads the index, drops records whose files have gone, and rebuilds from leftover PNGs
    /// when the index is missing or unreadable. Call on `queue`.
    func load() -> [HistoryRecord] {
        loadLocked()
    }

    func snapshot() -> [HistoryRecord] { records }

    func diskBytes() -> Int {
        records.reduce(0) { $0 + $1.bytes }
    }

    /// Writes the PNG, a thumbnail, and the index. Returns the new list, newest first.
    /// A failed rewrite deletes the old files and drops the row: privacy wins.
    /// Call on `queue`.
    @discardableResult
    func write(id: UUID, png: Data, scale: CGFloat, date: Date, appName: String?, keep: HistoryKeep, resetText: Bool) -> [HistoryRecord] {
        ensureDirectory()
        if failNextWrite {
            failNextWrite = false
            dropFailedWriteLocked(id)
            return records
        }
        let pngURL = pngURL(for: id)
        do {
            try png.write(to: pngURL, options: .atomic)
        } catch {
            dropFailedWriteLocked(id)
            return records
        }
        let thumb = Self.thumbnailJPEG(from: png)
        if let thumb {
            try? thumb.write(to: thumbURL(for: id), options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: thumbURL(for: id))
        }
        let size = Self.pixelSize(of: png) ?? (0, 0)
        let bytes = png.count + (thumb?.count ?? 0)
        let previous = records.first { $0.id == id }
        let record = HistoryRecord(
            id: id, date: previous?.date ?? date, appName: appName ?? previous?.appName,
            pixelWidth: size.0, pixelHeight: size.1,
            scale: scale, text: resetText ? nil : previous?.text, bytes: bytes,
            revision: (previous?.revision ?? -1) + 1
        )
        records.removeAll { $0.id == id }
        records.append(record)
        records.sort { $0.date > $1.date }
        pruneLocked(keep: keep)
        saveIndexLocked()
        return records
    }

    /// Writes text only when the row is still at `revision`. A late OCR result is ignored.
    func setText(id: UUID, text: String?, revision: Int) -> [HistoryRecord]? {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return records }
        guard records[index].revision == revision else { return nil }
        records[index].text = text
        saveIndexLocked()
        return records
    }

    func setText(id: UUID, text: String?) -> [HistoryRecord] {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return records }
        records[index].text = text
        saveIndexLocked()
        return records
    }

    func setDate(id: UUID, date: Date) -> [HistoryRecord] {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return records }
        records[index].date = date
        records.sort { $0.date > $1.date }
        saveIndexLocked()
        return records
    }

    func remove(ids: Set<UUID>) -> [HistoryRecord] {
        for id in ids { deleteFilesLocked(id) }
        records.removeAll { ids.contains($0.id) }
        saveIndexLocked()
        return records
    }

    /// Puts records back after undo. Call on `queue`.
    func restore(_ restored: [HistoryRecord], files: [(UUID, Data, Data?)]) -> [HistoryRecord] {
        ensureDirectory()
        for (id, png, thumb) in files {
            try? png.write(to: pngURL(for: id), options: .atomic)
            if let thumb { try? thumb.write(to: thumbURL(for: id), options: .atomic) }
        }
        for record in restored {
            records.removeAll { $0.id == record.id }
        }
        records.append(contentsOf: restored)
        records.sort { $0.date > $1.date }
        saveIndexLocked()
        return records
    }

    func pngData(for id: UUID) -> Data? {
        try? Data(contentsOf: pngURL(for: id))
    }

    func thumbData(for id: UUID) -> Data? {
        try? Data(contentsOf: thumbURL(for: id))
    }

    func prune(keep: HistoryKeep) -> [HistoryRecord] {
        pruneLocked(keep: keep)
        saveIndexLocked()
        return records
    }

    func bumpGeneration() {
        generationLock.lock()
        generationValue += 1
        generationLock.unlock()
    }

    func markSettled(_ id: UUID) {
        settled.insert(id)
    }

    func isSettled(_ id: UUID) -> Bool {
        settled.contains(id)
    }

    func contains(_ id: UUID) -> Bool {
        records.contains { $0.id == id }
    }

    func revision(of id: UUID) -> Int? {
        records.first { $0.id == id }?.revision
    }

    func removeAll() {
        bumpGeneration()
        wipeLocked()
    }

    /// Deletes the files after the generation has already been bumped, so a new add can proceed.
    func wipe() {
        wipeLocked()
    }

    private func wipeLocked() {
        for record in records { deleteFilesLocked(record.id) }
        records = []
        settled.removeAll()
        saveIndexLocked()
        // Orphans from a crash or a corrupt index go too, but only files this store named.
        removeOrphansLocked()
    }

    /// Items that still have no recognised text, oldest last so the newest is searched first.
    func needingOCR() -> [HistoryRecord] {
        records.filter { $0.text == nil }
    }

    /// Runs `body` on the store queue and waits. Safe from the main thread for small reads.
    func sync<T>(_ body: () -> T) -> T {
        queue.sync(execute: body)
    }

    // MARK: Load and prune

    @discardableResult
    private func loadLocked() -> [HistoryRecord] {
        ensureDirectory()
        var loaded: [HistoryRecord] = []
        if let data = try? Data(contentsOf: indexURL),
           let decoded = try? JSONDecoder().decode([HistoryRecord].self, from: data) {
            loaded = decoded
        } else {
            loaded = rebuildLocked()
        }
        records = loaded.filter { FileManager.default.fileExists(atPath: pngURL(for: $0.id).path) }
            .map { record in
                var record = record
                record.bytes = fileBytesLocked(record.id)
                return record
            }
        records.sort { $0.date > $1.date }
        removeOrphansLocked()
        saveIndexLocked()
        return records
    }

    /// A missing or corrupt index: keep whatever PNGs are still readable.
    private func rebuildLocked() -> [HistoryRecord] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey])) ?? []
        return files.compactMap { url -> HistoryRecord? in
            guard Self.isOwnedImage(url, extension: "png"),
                  let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
                  let png = try? Data(contentsOf: url) else { return nil }
            let size = Self.pixelSize(of: png) ?? (0, 0)
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
            if !FileManager.default.fileExists(atPath: thumbURL(for: id).path), let thumb = Self.thumbnailJPEG(from: png) {
                try? thumb.write(to: thumbURL(for: id), options: .atomic)
            }
            return HistoryRecord(
                id: id, date: date, appName: nil, pixelWidth: size.0, pixelHeight: size.1,
                scale: Self.scale(of: png), text: nil, bytes: fileBytesLocked(id)
            )
        }
    }

    private func pruneLocked(keep: HistoryKeep) {
        if let oldest = keep.oldestDate {
            let stale = records.filter { $0.date < oldest }
            for record in stale { deleteFilesLocked(record.id) }
            records.removeAll { $0.date < oldest }
        }
        while records.count > countLimit, let last = records.last {
            deleteFilesLocked(last.id)
            records.removeLast()
        }
        var total = records.reduce(0) { $0 + $1.bytes }
        while total > byteLimit, let last = records.last {
            total -= last.bytes
            deleteFilesLocked(last.id)
            records.removeLast()
        }
    }

    private func saveIndexLocked() {
        ensureDirectory()
        guard let data = try? JSONEncoder().encode(records) else { return }
        try? data.write(to: indexURL, options: .atomic)
    }

    private func deleteFilesLocked(_ id: UUID) {
        try? FileManager.default.removeItem(at: pngURL(for: id))
        try? FileManager.default.removeItem(at: thumbURL(for: id))
    }

    /// A rewrite that cannot land must not leave the previous pixels or thumbnail behind.
    private func dropFailedWriteLocked(_ id: UUID) {
        deleteFilesLocked(id)
        records.removeAll { $0.id == id }
        saveIndexLocked()
    }

    private func fileBytesLocked(_ id: UUID) -> Int {
        let png = (try? FileManager.default.attributesOfItem(atPath: pngURL(for: id).path)[.size] as? Int) ?? 0
        let thumb = (try? FileManager.default.attributesOfItem(atPath: thumbURL(for: id).path)[.size] as? Int) ?? 0
        return png + thumb
    }

    private func removeOrphansLocked() {
        let keep = Set(records.map(\.id.uuidString))
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey])) ?? []
        for file in files {
            if file.lastPathComponent == "index.json" { continue }
            guard Self.isOwnedImage(file, extension: "png") || Self.isOwnedImage(file, extension: "jpg") else { continue }
            let name = file.deletingPathExtension().lastPathComponent
            if !keep.contains(name) { try? FileManager.default.removeItem(at: file) }
        }
    }

    /// Regular `<UUID>.png` or `<UUID>.jpg` only. Directories and anything else stay put.
    static func isOwnedImage(_ url: URL, extension ext: String) -> Bool {
        guard url.pathExtension.lowercased() == ext,
              UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil else { return false }
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
        return values?.isRegularFile == true && values?.isDirectory != true
    }

    private func ensureDirectory() {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    // MARK: Images

    static func pixelSize(of png: Data) -> (Int, Int)? {
        guard let source = CGImageSourceCreateWithData(png as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return (width, height)
    }

    static func scale(of png: Data) -> CGFloat {
        guard let source = CGImageSourceCreateWithData(png as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let dpi = props[kCGImagePropertyDPIWidth] as? Double, dpi > 72 else { return 1 }
        return CGFloat((dpi / 72).rounded())
    }

    /// Small JPEG for the strip. ImageIO scales without decoding the full PNG into a bitmap we keep.
    static func thumbnailJPEG(from png: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(png as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: thumbnailPixels,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return ImageCoding.encode(image, scale: 1, type: .jpeg, quality: 0.72)
    }

    static func decodeThumbnail(at url: URL, maxPixels: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// OCR for search. Always returns a string so a failed read is not retried forever.
    static func recognise(_ png: Data) -> String {
        guard let source = CGImageSourceCreateWithData(png as CFData, nil) else { return "" }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 1600,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return "" }
        let request = VNRecognizeTextRequest()
        // Accurate is slower, but this only runs once the user has stopped capturing.
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.automaticallyDetectsLanguage = true
        try? VNImageRequestHandler(cgImage: image).perform([request])
        var lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        if lines.isEmpty {
            request.recognitionLevel = .fast
            try? VNImageRequestHandler(cgImage: image).perform([request])
            lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        }
        return lines.isEmpty ? "" : lines.joined(separator: "\n")
    }
}

enum HistoryKeep: String, CaseIterable, Identifiable, Sendable {
    case day, week, month, forever
    var id: String { rawValue }

    var title: String {
        switch self {
        case .day: L("1 day")
        case .week: L("1 week")
        case .month: L("1 month")
        case .forever: L("Forever")
        }
    }

    var oldestDate: Date? {
        let day: TimeInterval = 24 * 60 * 60
        switch self {
        case .day: return Date().addingTimeInterval(-day)
        case .week: return Date().addingTimeInterval(-7 * day)
        case .month: return Date().addingTimeInterval(-30 * day)
        case .forever: return nil
        }
    }
}
