import AppKit
import Combine
import ImageIO
import SwiftUI

/// Recent captures, kept on this Mac so they can be copied, dragged or annotated again.
@MainActor
final class CaptureHistory {
    static let shared = CaptureHistory()

    private let store: HistoryStore
    private(set) var records: [HistoryRecord] = []
    private var pendingWrites = 0
    /// File reads for delete and undo, kept off the main thread.
    private var pendingIO = 0
    /// Captures whose delayed write has not landed yet, so quit can flush them.
    private var pendingCaptures: [(Capture, UUID, Int)] = []
    private var lastAdd = Date.distantPast
    private var ocrWork: DispatchWorkItem?
    private var ocrRunning = false
    private var loaded = false
    /// Bumped on clear, redirect and disable so a late main-thread callback cannot restore rows.
    private var generation = 0
    private var loadWaiters: [CheckedContinuation<Void, Never>] = []
    /// Live captures keyed by history id, so the editor and Last Capture share one object.
    private let liveCaptures = NSMapTable<NSUUID, Capture>.strongToWeakObjects()
    private var terminateWatch: Any?
    /// Bytes currently on disk, kept so Settings never has to stat files on the main thread.
    private(set) var diskBytes = 0

    static let didChange = Notification.Name("ShotputHistoryDidChange")

    /// Application Support/Shotput/History. Tests redirect away from this before any load.
    static var defaultDirectory: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("Shotput", isDirectory: true)
            .appendingPathComponent("History", isDirectory: true)
    }

    /// The folder an older Shotput used. The harness checks this stays untouched too.
    static var legacyDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("History", isDirectory: true)
    }

    private init() {
        store = HistoryStore(directory: Self.defaultDirectory)
    }

    /// Tests point the store at a temporary folder and skip Application Support.
    func useDirectory(_ url: URL) {
        store.sync { store.setDirectory(url) }
        records = []
        loaded = false
        diskBytes = 0
        pendingWrites = 0
        pendingCaptures = []
        liveCaptures.removeAllObjects()
        generation += 1
    }

    var directoryForTesting: URL { store.sync { store.directory } }

    var pendingCountForTesting: Int { pendingCaptures.count }

    func liveCapture(for id: UUID) -> Capture? { liveCaptures.object(forKey: id as NSUUID) }

    func blockStoreForTesting(_ seconds: TimeInterval) {
        store.queue.async { Thread.sleep(forTimeInterval: seconds) }
    }

    func failNextWriteForTesting() {
        store.sync { store.failNextWrite = true }
    }

    func setLimitsForTesting(count: Int, bytes: Int) {
        store.sync {
            store.countLimit = count
            store.byteLimit = bytes
        }
    }

    /// Called once at launch. Must not read the disk on the main thread.
    func start() {
        HistorySettings.shared.objectWillChange.send()
        if terminateWatch == nil {
            terminateWatch = NotificationCenter.default.addObserver(
                forName: NSApplication.willTerminateNotification, object: nil, queue: .main
            ) { _ in
                MainActor.assumeIsolated { CaptureHistory.shared.flushPending() }
            }
        }
        let enabled = HistorySettings.shared.isEnabled
        let keep = HistorySettings.shared.keep
        let started = generation
        store.queue.async { [store] in
            var loaded = store.load()
            if enabled {
                loaded = store.prune(keep: keep)
            } else {
                store.removeAll()
                loaded = []
            }
            let bytes = store.diskBytes()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    CaptureHistory.shared.finishLoad(loaded, bytes: bytes, generation: started)
                }
            }
        }
    }

    private func finishLoad(_ records: [HistoryRecord], bytes: Int, generation: Int) {
        guard generation == self.generation else { return }
        self.records = records
        diskBytes = bytes
        loaded = true
        loadWaiters.forEach { $0.resume() }
        loadWaiters.removeAll()
        notify()
        scheduleOCR()
    }

    func waitUntilLoaded() async {
        if loaded { return }
        await withCheckedContinuation { loadWaiters.append($0) }
    }

    func waitUntilReady() {
        let deadline = Date().addingTimeInterval(4)
        while !loaded, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }

    /// Blocks the caller until delayed writes have landed. Tests only.
    func waitUntilIdle() {
        let deadline = Date().addingTimeInterval(8)
        while (pendingWrites > 0 || pendingIO > 0), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        store.queue.sync {}
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    /// Called for every capture as it's delivered, on the hot path: return at once.
    func add(_ capture: Capture) {
        guard HistorySettings.shared.isEnabled else { return }
        lastAdd = Date()
        ocrWork?.cancel()
        let id = UUID()
        capture.historyID = id
        capture.historyRevision = 0
        remember(capture)
        pendingWrites += 1
        // Read the generation without waiting: the store queue may be encoding a PNG.
        let generation = store.generation
        pendingCaptures.append((capture, id, generation))
        let date = capture.date
        let appName = capture.appName
        let keep = HistorySettings.shared.keep
        let mainGeneration = self.generation
        // Leave the clipboard alone: it encodes on a higher QoS queue and should finish first.
        store.queue.asyncAfter(deadline: .now() + 0.35) { [store] in
            CaptureHistory.writePending(
                store: store, capture: capture, id: id, generation: generation,
                mainGeneration: mainGeneration, date: date, appName: appName, keep: keep, resetText: false
            )
        }
    }

    /// Writes anything still inside the 0.35 s delay, for example as the app quits.
    func flushPending() {
        let pending = pendingCaptures
        pendingCaptures = []
        let keep = HistorySettings.shared.keep
        store.sync {
            for (capture, id, generation) in pending {
                guard store.generation == generation, let png = capture.png() else { continue }
                _ = store.write(id: id, png: png.data, scale: png.scale, date: capture.date, appName: capture.appName, keep: keep, resetText: false)
                store.markSettled(id)
            }
        }
        records = store.sync { store.snapshot() }
        diskBytes = store.sync { store.diskBytes() }
        notify()
    }

    /// The editor flattened new pixels into this capture. History should hold that version.
    /// A capture that was never in history, or whose row was deleted, is left alone.
    /// A stale revision is ignored so an older editor cannot put the original pixels back.
    func noteEdit(_ capture: Capture) {
        guard HistorySettings.shared.isEnabled, let id = capture.historyID else { return }
        guard let current = records.first(where: { $0.id == id }) else {
            return rewritePending(capture, id)
        }
        if let live = liveCapture(for: id), live !== capture { return }
        guard capture.historyRevision == current.revision else { return }
        lastAdd = Date()
        ocrWork?.cancel()
        pendingWrites += 1
        let nextRevision = current.revision + 1
        capture.historyRevision = nextRevision
        remember(capture)
        if let index = records.firstIndex(where: { $0.id == id }) {
            records[index].revision = nextRevision
            records[index].text = nil
        }
        HistoryThumbnails.shared.drop(id)
        HistoryDragClones.discard([id])
        notify()
        let generation = store.generation
        let mainGeneration = self.generation
        let date = capture.date
        let appName = capture.appName
        let keep = HistorySettings.shared.keep
        store.queue.async { [store] in
            guard store.generation == generation, store.contains(id) else {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        CaptureHistory.shared.finishWrite(id, records: nil, bytes: nil, generation: mainGeneration)
                    }
                }
                return
            }
            CaptureHistory.writePending(
                store: store, capture: capture, id: id, generation: generation,
                mainGeneration: mainGeneration, date: date, appName: appName, keep: keep, resetText: true
            )
        }
    }

    /// Edited while its first save was still on the way. The save takes the pixels as they are when
    /// it runs, so this only matters if it had already begun; the store then has the old ones.
    private func rewritePending(_ capture: Capture, _ id: UUID) {
        guard let pending = pendingCaptures.first(where: { $0.1 == id }) else { return }
        pendingWrites += 1
        let date = capture.date, appName = capture.appName, keep = HistorySettings.shared.keep
        let mainGeneration = generation
        store.queue.async { [store] in
            CaptureHistory.writePending(
                store: store, capture: capture, id: id, generation: pending.2,
                mainGeneration: mainGeneration, date: date, appName: appName, keep: keep, resetText: true, isFirst: false
            )
        }
    }

    nonisolated private static func writePending(
        store: HistoryStore, capture: Capture, id: UUID, generation: Int, mainGeneration: Int,
        date: Date, appName: String?, keep: HistoryKeep, resetText: Bool, isFirst: Bool = true
    ) {
        if resetText, store.generation == generation, store.contains(id), capture.png() == nil {
            // The edited picture can't be made, and the one it replaces may show what was covered.
            let records = store.remove(ids: [id])
            let bytes = store.diskBytes()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    CaptureHistory.shared.finishWrite(id, records: records, bytes: bytes, generation: mainGeneration)
                }
            }
            return
        }
        guard store.generation == generation, resetText || !store.isSettled(id), let png = capture.png() else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    CaptureHistory.shared.finishWrite(id, records: nil, bytes: nil, generation: mainGeneration)
                }
            }
            return
        }
        if resetText, !store.contains(id) {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    CaptureHistory.shared.finishWrite(id, records: nil, bytes: nil, generation: mainGeneration, isFirst: isFirst)
                }
            }
            return
        }
        _ = store.write(id: id, png: png.data, scale: png.scale, date: date, appName: appName, keep: keep, resetText: resetText)
        let records = store.snapshot()
        let bytes = store.diskBytes()
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                CaptureHistory.shared.finishWrite(id, records: records, bytes: bytes, generation: mainGeneration)
            }
        }
    }

    private func finishWrite(_ id: UUID, records: [HistoryRecord]?, bytes: Int?, generation: Int, isFirst: Bool = true) {
        pendingWrites = max(0, pendingWrites - 1)
        // An early rewrite can come back before the first save, which quitting still has to flush.
        if isFirst || records?.contains(where: { $0.id == id }) == true { pendingCaptures.removeAll { $0.1 == id } }
        guard generation == self.generation else { return }
        if let records, let bytes {
            self.records = records
            diskBytes = bytes
            if let record = records.first(where: { $0.id == id }), let live = liveCapture(for: id) {
                live.historyRevision = record.revision
            }
            notify()
            scheduleOCR()
        }
    }

    /// The capture for a history item, read off the main thread, or the one already open for it.
    func loadCapture(for record: HistoryRecord, completion: @escaping @MainActor (Capture) -> Void) {
        if let live = liveCapture(for: record.id) { return completion(live) }
        pngDataAsync(for: [record]) { data in
            let history = CaptureHistory.shared
            if let live = history.liveCapture(for: record.id) { return completion(live) }
            guard let png = data.first ?? nil, let image = Self.image(from: png) else { return }
            completion(history.adopt(image, for: record))
        }
    }

    private func adopt(_ image: CGImage, for record: HistoryRecord) -> Capture {
        let capture = Capture(image: image, scale: record.scale)
        capture.appName = record.appName
        capture.historyID = record.id
        capture.historyRevision = record.revision
        remember(capture)
        return capture
    }

    /// The same, waiting for the disk. Tests only.
    func capture(for record: HistoryRecord) -> Capture? {
        if let live = liveCapture(for: record.id) { return live }
        let data = store.sync { store.pngData(for: record.id) }
        guard let data, let image = Self.image(from: data) else { return nil }
        return adopt(image, for: record)
    }

    func pngData(for record: HistoryRecord) -> Data? { store.sync { store.pngData(for: record.id) } }

    /// Reads PNG bytes off the main thread. Copy, save and open use this so Return can close at once.
    func pngDataAsync(for records: [HistoryRecord], completion: @escaping @MainActor ([Data?]) -> Void) {
        let ids = records.map(\.id)
        let started = generation
        store.queue.async { [store] in
            let data = ids.map { store.pngData(for: $0) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard started == CaptureHistory.shared.generation else { return }
                    completion(data)
                }
            }
        }
    }

    func pngURL(for record: HistoryRecord) -> URL { store.pngURL(for: record.id) }

    func thumbnailURL(for record: HistoryRecord) -> URL { store.thumbURL(for: record.id) }

    func toggle() {
        HistoryPanel.shared.toggle()
    }

    func search(_ query: String) -> [HistoryRecord] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return records }
        let tokens = trimmed.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        return records.filter { record in
            let haystack = Self.haystack(for: record)
            return tokens.allSatisfy { haystack.contains($0) }
        }
    }

    /// Removes items and returns what undo needs. Memory updates at once; files move off the main thread.
    @discardableResult
    func remove(_ ids: [UUID]) -> HistoryUndo? {
        let doomed = records.filter { ids.contains($0.id) }
        guard !doomed.isEmpty else { return nil }
        records.removeAll { ids.contains($0.id) }
        notify()
        for id in doomed.map(\.id) {
            HistoryThumbnails.shared.drop(id)
            liveCaptures.removeObject(forKey: id as NSUUID)
        }
        HistoryDragClones.discard(doomed.map(\.id))
        let undo = HistoryUndo(records: doomed)
        pendingIO += 1
        let started = generation
        store.queue.async { [store] in
            var files: [(HistoryRecord, Data, Data?)] = []
            for record in doomed {
                guard let png = store.pngData(for: record.id) else { continue }
                files.append((record, png, store.thumbData(for: record.id)))
            }
            undo.files = files
            _ = store.remove(ids: Set(doomed.map(\.id)))
            let bytes = store.diskBytes()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let history = CaptureHistory.shared
                    history.pendingIO = max(0, history.pendingIO - 1)
                    guard started == history.generation else { return }
                    history.diskBytes = bytes
                }
            }
        }
        return undo
    }

    func undo(_ undo: HistoryUndo) {
        records.append(contentsOf: undo.records.filter { record in !records.contains { $0.id == record.id } })
        records.sort { $0.date > $1.date }
        notify()
        pendingIO += 1
        let started = generation
        store.queue.async { [store] in
            let next = store.restore(undo.records, files: undo.files.map { ($0.0.id, $0.1, $0.2) })
            let bytes = store.diskBytes()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let history = CaptureHistory.shared
                    history.pendingIO = max(0, history.pendingIO - 1)
                    guard started == history.generation else { return }
                    history.records = next
                    history.diskBytes = bytes
                    history.notify()
                }
            }
        }
    }

    func clear() {
        generation += 1
        // Bump at once so a capture added straight after Clear is not dropped.
        store.bumpGeneration()
        store.queue.async { [store] in store.wipe() }
        records = []
        diskBytes = 0
        pendingCaptures = []
        liveCaptures.removeAllObjects()
        HistoryThumbnails.shared.removeAll()
        HistoryDragClones.discardAll()
        notify()
    }

    func pruneNow() {
        let keep = HistorySettings.shared.keep
        let started = generation
        pendingIO += 1
        store.queue.async { [store] in
            let next = store.prune(keep: keep)
            let bytes = store.diskBytes()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let history = CaptureHistory.shared
                    history.pendingIO = max(0, history.pendingIO - 1)
                    guard started == history.generation else { return }
                    history.records = next
                    history.diskBytes = bytes
                    history.notify()
                }
            }
        }
    }

    func setDateForTesting(_ id: UUID, _ date: Date) {
        records = store.sync { store.setDate(id: id, date: date) }
        notify()
    }

    func reloadFromDisk() {
        let snapshot = store.sync { () -> ([HistoryRecord], Int) in
            (store.load(), store.diskBytes())
        }
        records = snapshot.0
        diskBytes = snapshot.1
        loaded = true
        notify()
    }

    /// Turns history off after the user confirmed: nothing more is written, and what was kept goes.
    func disableAndClear() {
        HistorySettings.shared.isEnabled = false
        clear()
    }

    private func remember(_ capture: Capture) {
        guard let id = capture.historyID else { return }
        liveCaptures.setObject(capture, forKey: id as NSUUID)
    }

    private func notify() {
        NotificationCenter.default.post(name: Self.didChange, object: nil)
        HistorySettings.shared.refreshSize()
    }

    // MARK: OCR

    /// Search works from app names and dates at once. Text is read later, one capture at a time,
    /// and only after capturing has been quiet for a few seconds.
    private func scheduleOCR() {
        ocrWork?.cancel()
        guard HistorySettings.shared.isEnabled, HistorySettings.shared.searchesText else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.runOCR() }
        }
        ocrWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    func runOCRForTesting() {
        lastAdd = Date.distantPast
        ocrRunning = false
        runOCR()
    }

    private func runOCR() {
        guard HistorySettings.shared.searchesText, !ocrRunning else { return }
        guard Date().timeIntervalSince(lastAdd) >= 3 else {
            scheduleOCR()
            return
        }
        let pending = records.filter { $0.text == nil }
        guard let next = pending.first else { return }
        ocrRunning = true
        let id = next.id
        let revision = next.revision
        let started = generation
        store.queue.async { [store] in
            let png = store.pngData(for: id)
            store.ocrQueue.async {
                // One try: a miss is stored as "" so this item is not picked again.
                let text = png.map { HistoryStore.recognise($0) } ?? ""
                store.queue.async {
                    let records = store.setText(id: id, text: text, revision: revision)
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            let history = CaptureHistory.shared
                            history.ocrRunning = false
                            guard started == history.generation else { return }
                            if let records { history.records = records }
                            history.notify()
                            history.runOCR()
                        }
                    }
                }
            }
        }
    }

    /// Tests read every pending item once, off the store queue, the same way production OCR does.
    func finishOCRForTesting() {
        lastAdd = Date.distantPast
        ocrRunning = false
        let pending = records.filter { $0.text == nil }
        for record in pending {
            let png = store.sync { store.pngData(for: record.id) }
            let text = png.map { HistoryStore.recognise($0) } ?? ""
            records = store.sync { store.setText(id: record.id, text: text, revision: record.revision) } ?? records
        }
        notify()
    }

    func resetOCRForTesting() {
        let ids = records.map(\.id)
        records = store.sync {
            var next = store.snapshot()
            for id in ids { next = store.setText(id: id, text: nil) }
            return next
        }
    }

    // MARK: Search helpers

    static func haystack(for record: HistoryRecord) -> String {
        var parts: [String] = []
        if let appName = record.appName { parts.append(appName) }
        if let text = record.text { parts.append(text) }
        parts.append(contentsOf: dateWords(for: record.date))
        parts.append("\(record.pixelWidth) \(record.pixelHeight)")
        return parts.joined(separator: " ").lowercased()
    }

    static func dateWords(for date: Date) -> [String] {
        var words: [String] = []
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { words += ["today", L("today")] }
        if calendar.isDateInYesterday(date) { words += ["yesterday", L("yesterday")] }
        let weekday = DateFormatter()
        weekday.locale = .current
        weekday.dateFormat = "EEEE"
        words.append(weekday.string(from: date))
        weekday.dateFormat = "EEE"
        words.append(weekday.string(from: date))
        let month = DateFormatter()
        month.locale = .current
        month.dateFormat = "MMMM"
        words.append(month.string(from: date))
        month.dateFormat = "MMM"
        words.append(month.string(from: date))
        words.append(relativeLabel(for: date))
        return words
    }

    static func relativeLabel(for date: Date, now: Date = Date()) -> String {
        let seconds = now.timeIntervalSince(date)
        if seconds < 45 { return L("Just now") }
        if seconds < 3600 { return String(format: L("%d min ago"), max(1, Int(seconds / 60))) }
        if seconds < 86400 { return String(format: L("%d hr ago"), max(1, Int(seconds / 3600))) }
        if Calendar.current.isDateInYesterday(date) { return L("Yesterday") }
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter.string(from: date)
    }

    static func caption(for record: HistoryRecord) -> String {
        let time = relativeLabel(for: record.date)
        if let app = record.appName, !app.isEmpty { return "\(time) · \(app)" }
        return time
    }

    private static func image(from data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
}

/// What undo needs to put deleted items back. Held in memory only: a deleted capture leaves
/// nothing on disk.
final class HistoryUndo {
    let records: [HistoryRecord]
    /// Filled and read on the store's queue, where the delete always runs before its undo.
    var files: [(HistoryRecord, Data, Data?)] = []

    init(records: [HistoryRecord]) { self.records = records }
}

/// Drag clones live under the captures temp folder, one directory per history id.
enum HistoryDragClones {
    private static var dragging: Set<UUID> = []
    private static var discarded: Set<UUID> = []

    static func folder(for id: UUID) -> URL {
        Output.temporaryDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    static func begin(_ ids: [UUID]) {
        dragging.formUnion(ids)
    }

    static func end(_ ids: [UUID]) {
        dragging.subtract(ids)
        for id in ids where discarded.contains(id) { remove(id) }
    }

    static func discard(_ ids: [UUID]) {
        discarded.formUnion(ids)
        for id in ids where !dragging.contains(id) { remove(id) }
    }

    static func discardAll() {
        let folder = Output.temporaryDirectory
        let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        for item in items {
            guard let id = UUID(uuidString: item.lastPathComponent) else { continue }
            discard([id])
        }
    }

    private static func remove(_ id: UUID) {
        try? FileManager.default.removeItem(at: folder(for: id))
        discarded.remove(id)
    }
}

// MARK: Settings

final class HistorySettings: ObservableObject {
    static let shared = HistorySettings()

    private enum Key {
        static let enabled = "history.enabled"
        static let keep = "history.keep"
        static let searchesText = "history.searchesText"
    }

    @Published var isEnabled: Bool {
        didSet { UserDefaults.standard.set(isEnabled, forKey: Key.enabled) }
    }
    @Published var keep: HistoryKeep {
        didSet {
            UserDefaults.standard.set(keep.rawValue, forKey: Key.keep)
            MainActor.assumeIsolated { CaptureHistory.shared.pruneNow() }
        }
    }
    @Published var searchesText: Bool {
        didSet { UserDefaults.standard.set(searchesText, forKey: Key.searchesText) }
    }
    @Published private(set) var sizeLabel = ""

    private init() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Key.enabled) == nil { defaults.set(true, forKey: Key.enabled) }
        if defaults.object(forKey: Key.searchesText) == nil { defaults.set(true, forKey: Key.searchesText) }
        isEnabled = defaults.bool(forKey: Key.enabled)
        keep = HistoryKeep(rawValue: defaults.string(forKey: Key.keep) ?? "") ?? .week
        searchesText = defaults.bool(forKey: Key.searchesText)
        refreshSize()
    }

    func refreshSize() {
        MainActor.assumeIsolated {
            let bytes = CaptureHistory.shared.diskBytes
            let count = CaptureHistory.shared.records.count
            sizeLabel = Self.describe(count: count, bytes: bytes)
        }
    }

    static func describe(count: Int, bytes: Int) -> String {
        let size = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
        if count == 0 { return L("Nothing kept") }
        if count == 1 { return String(format: L("1 capture, %@"), size) }
        return String(format: L("%d captures, %@"), count, size)
    }
}

/// History's part of Settings → Capture.
struct HistorySection: View {
    @ObservedObject private var settings = HistorySettings.shared
    @State private var confirmsClear = false
    @State private var confirmsOff = false
    @State private var wantsOn = true

    var body: some View {
        Section {
            SettingsToggle(
                title: L("Keep recent captures"),
                subtitle: L("History stays on this Mac."),
                symbol: "square.stack.fill", tint: Palette.Vivid.blue,
                isOn: Binding(
                    get: { settings.isEnabled },
                    set: { on in
                        if on {
                            settings.isEnabled = true
                        } else {
                            wantsOn = false
                            confirmsOff = true
                        }
                    }
                )
            )
            if settings.isEnabled {
                SettingsPicker(
                    title: L("Keep for"), symbol: "calendar", tint: Palette.Vivid.orange,
                    options: HistoryKeep.allCases, label: \.title, selection: $settings.keep
                )
                SettingsToggle(
                    title: L("Search text in captures"),
                    subtitle: L("Reads text on this Mac so a capture can be found by what it says."),
                    symbol: "text.magnifyingglass", tint: Palette.Vivid.green,
                    isOn: $settings.searchesText
                )
                SettingsRow(title: L("Clear History"), subtitle: settings.sizeLabel, symbol: "trash", tint: Palette.Vivid.red) {
                    Button(L("Clear…")) { confirmsClear = true }
                        .disabled(CaptureHistory.shared.records.isEmpty)
                }
            }
        } header: {
            Text(L("Capture History"))
        } footer: {
            Text(L("Press the capture history shortcut to get a recent capture back. Nothing is sent anywhere."))
                .settingsFooter()
        }
        .onAppear {
            wantsOn = settings.isEnabled
            settings.refreshSize()
        }
        .confirmationDialog(L("Clear capture history?"), isPresented: $confirmsClear) {
            Button(L("Clear History"), role: .destructive) { CaptureHistory.shared.clear() }
            Button(L("Cancel"), role: .cancel) {}
        } message: {
            Text(String(format: L("This removes %@ from this Mac."), settings.sizeLabel))
        }
        .confirmationDialog(L("Turn off capture history?"), isPresented: $confirmsOff) {
            Button(L("Turn Off and Delete"), role: .destructive) {
                CaptureHistory.shared.disableAndClear()
            }
            Button(L("Cancel"), role: .cancel) {
                wantsOn = true
            }
        } message: {
            Text(L("This removes every capture kept on this Mac."))
        }
    }
}
