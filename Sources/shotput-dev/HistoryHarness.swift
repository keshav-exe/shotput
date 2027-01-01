import AppKit
import CoreText
@testable import ShotputKit

@MainActor
func historyHarness(to path: String) {
    var failures = 0
    func expect(_ condition: Bool, _ label: String) {
        print(condition ? "  ok    \(label)" : "  FAIL  \(label)")
        if !condition { failures += 1 }
    }

    func fingerprint(_ url: URL) -> String {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return "missing" }
        guard isDir.boolValue else {
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            return "file:\(values?.fileSize ?? -1):\(values?.contentModificationDate?.timeIntervalSince1970 ?? 0)"
        }
        let items = ((try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isDirectoryKey])) ?? [])
            .map { item -> String in
                let values = try? item.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isDirectoryKey])
                return "\(item.lastPathComponent):\(values?.isDirectory == true ? "d" : "f"):\(values?.fileSize ?? -1):\(values?.contentModificationDate?.timeIntervalSince1970 ?? 0)"
            }
            .sorted()
        return items.joined(separator: "|")
    }

    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)

    // Snapshot the real folders before anything can load, prune or write.
    let defaultBefore = fingerprint(CaptureHistory.defaultDirectory)
    let legacyBefore = fingerprint(CaptureHistory.legacyDirectory)

    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("shotput-history-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }

    let history = CaptureHistory.shared
    history.useDirectory(folder)

    let defaults = UserDefaults.standard
    let prefKeys = ["history.enabled", "history.keep", "history.searchesText"]
    let savedPrefs: [String: Any?] = Dictionary(uniqueKeysWithValues: prefKeys.map { ($0, defaults.object(forKey: $0)) })
    defer {
        for key in prefKeys {
            if let value = savedPrefs[key] ?? nil {
                defaults.set(value, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }
        HistorySettings.shared.isEnabled = defaults.object(forKey: "history.enabled") as? Bool ?? true
        HistorySettings.shared.keep = HistoryKeep(rawValue: defaults.string(forKey: "history.keep") ?? "") ?? .week
        HistorySettings.shared.searchesText = defaults.object(forKey: "history.searchesText") as? Bool ?? true
    }

    let settings = HistorySettings.shared
    settings.isEnabled = true
    settings.searchesText = false
    settings.keep = .forever
    history.setLimitsForTesting(count: 200, bytes: 1_000_000_000)
    history.start()
    history.waitUntilReady()

    expect(history.directoryForTesting.standardizedFileURL == folder.standardizedFileURL,
           "the harness store is the temporary folder")
    expect(fingerprint(CaptureHistory.defaultDirectory) == defaultBefore,
           "the harness never touches Application Support/Shotput/History")
    expect(fingerprint(CaptureHistory.legacyDirectory) == legacyBefore,
           "the harness never touches the old Application Support/History folder")

    func shot(color: UInt, label: String, size: CGSize = CGSize(width: 320, height: 200)) -> Capture {
        let image = bitmap(width: Int(size.width), height: Int(size.height)) { ctx in
            ctx.setFillColor(rgb(color))
            ctx.fill(CGRect(origin: .zero, size: size))
            ctx.setFillColor(rgb(0xFFFFFF))
            ctx.fill(CGRect(x: 16, y: 16, width: 80, height: 24))
        }
        let capture = Capture(image: image, scale: 2)
        capture.appName = label
        return capture
    }

    func pixel(_ data: Data?) -> UInt32? {
        guard let data, let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        var pixel = [UInt8](repeating: 0, count: 4)
        let ctx = CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return UInt32(pixel[0]) << 16 | UInt32(pixel[1]) << 8 | UInt32(pixel[2])
    }

    print("history")

    // Add and reload.
    let safari = shot(color: 0x1F6FE5, label: "Safari")
    history.add(safari)
    expect(history.records.isEmpty, "add returns before the write lands")
    history.waitUntilIdle()
    expect(history.records.count == 1, "a capture is kept")
    expect(history.records.first?.appName == "Safari", "the app name is stored")
    expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("index.json").path), "the index is written")
    let firstID = history.records[0].id
    expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("\(firstID.uuidString).png").path), "the PNG is written")
    expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("\(firstID.uuidString).jpg").path), "the thumbnail is written")

    history.reloadFromDisk()
    expect(history.records.count == 1 && history.records[0].id == firstID, "reload restores the index")
    expect(history.records[0].pixelWidth == 320 && history.records[0].scale == 2, "pixel size and scale are kept")

    // Search by app name works without OCR.
    history.add(shot(color: 0x30A46C, label: "Notes"))
    history.waitUntilIdle()
    expect(history.search("safari").count == 1, "search finds a capture by app name")
    expect(history.search("today").count == 2, "search finds captures by a date word")
    expect(history.search("no-such-app").isEmpty, "a miss returns nothing")

    // Edit replaces the stored PNG.
    let before = history.pngData(for: history.records.first { $0.appName == "Safari" }!)
    let edited = bitmap(width: 320, height: 200) { ctx in
        ctx.setFillColor(rgb(0xE5484D))
        ctx.fill(CGRect(x: 0, y: 0, width: 320, height: 200))
    }
    safari.replaceImage(edited)
    expect(safari.historyID == firstID, "add stamps the capture with its history id")
    history.noteEdit(safari)
    history.waitUntilIdle()
    let after = history.records.first { $0.id == firstID }.flatMap { history.pngData(for: $0) }
    expect(after != nil && after != before, "an edit rewrites the history PNG")
    expect(history.records.contains { $0.id == firstID }, "the edited capture keeps its place in history")

    // A capture that was never in history must not rewrite a row.
    let stray = shot(color: 0xABCDEF, label: "Clipboard")
    let safariPNG = history.records.first { $0.id == firstID }.flatMap { history.pngData(for: $0) }
    history.noteEdit(stray)
    history.waitUntilIdle()
    expect(history.records.first { $0.id == firstID }.flatMap { history.pngData(for: $0) } == safariPNG,
           "editing a capture that was never in history leaves every row alone")

    // Remove and undo.
    let notesID = history.records.first { $0.appName == "Notes" }!.id
    let undo = history.remove([notesID])
    expect(history.records.contains { $0.id == notesID } == false, "remove drops the item")
    expect(undo != nil, "remove returns an undo token")
    history.waitUntilIdle()
    if let undo { history.undo(undo) }
    history.waitUntilIdle()
    expect(history.records.contains { $0.id == notesID }, "undo puts the item back")
    expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("\(notesID.uuidString).png").path), "undo restores the PNG")

    // Corrupt index rebuilds from leftover PNGs.
    try? Data("not json".utf8).write(to: folder.appendingPathComponent("index.json"))
    history.reloadFromDisk()
    expect(history.records.count == 2, "a corrupt index rebuilds from the PNG files")

    // Missing files are dropped.
    if let id = history.records.first?.id {
        try? FileManager.default.removeItem(at: folder.appendingPathComponent("\(id.uuidString).png"))
        history.reloadFromDisk()
        expect(history.records.contains { $0.id == id } == false, "a missing PNG drops that record")
    }

    // Prune by age.
    history.add(shot(color: 0xF76B15, label: "Mail"))
    history.waitUntilIdle()
    if let old = history.records.first(where: { $0.appName == "Mail" }) {
        history.setDateForTesting(old.id, Date().addingTimeInterval(-8 * 24 * 60 * 60))
        settings.keep = .week
        history.pruneNow()
        history.waitUntilIdle()
        expect(history.records.contains { $0.id == old.id } == false, "prune drops captures older than the keep window")
        settings.keep = .forever
        history.waitUntilIdle()
    }

    // Prune by count.
    history.setLimitsForTesting(count: 3, bytes: 1_000_000_000)
    for i in 0 ..< 5 {
        history.add(shot(color: 0x8E4EC6, label: "Count\(i)"))
    }
    history.waitUntilIdle()
    expect(history.records.count <= 3, "prune keeps at most the count cap, got \(history.records.count)")

    // Prune by bytes: a tiny cap should drop older items.
    history.clear()
    history.add(shot(color: 0x111111, label: "HeavyA", size: CGSize(width: 640, height: 400)))
    history.waitUntilIdle()
    let oneBytes = history.diskBytes
    history.setLimitsForTesting(count: 200, bytes: oneBytes + 100)
    history.add(shot(color: 0x222222, label: "HeavyB", size: CGSize(width: 640, height: 400)))
    history.waitUntilIdle()
    expect(history.diskBytes <= oneBytes + 100, "prune respects the disk cap, \(history.diskBytes) bytes")
    expect(history.records.contains { $0.appName == "HeavyB" }, "the newest capture is kept under the disk cap")
    history.setLimitsForTesting(count: 200, bytes: 1_000_000_000)

    // OCR search, once idle. Large black type on white, drawn with Core Text so Vision cannot miss it.
    let textShot = bitmap(width: 900, height: 220) { ctx in
        ctx.setFillColor(rgb(0xFFFFFF))
        ctx.fill(CGRect(x: 0, y: 0, width: 900, height: 220))
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 72, nil)
        let attrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: CGColor(gray: 0, alpha: 1),
        ]
        let attributed = CFAttributedStringCreate(nil, "SHOTPUT" as CFString, attrs as CFDictionary)!
        let line = CTLineCreateWithAttributedString(attributed)
        ctx.textPosition = CGPoint(x: 48, y: 80)
        CTLineDraw(line, ctx)
    }
    let readable = Capture(image: textShot, scale: 1)
    readable.appName = "TextEdit"
    history.add(readable)
    history.waitUntilIdle()
    expect(history.search("SHOTPUT").isEmpty, "search works before OCR has run")
    settings.searchesText = true
    history.finishOCRForTesting()
    expect(history.records.first { $0.appName == "TextEdit" }?.text?.localizedCaseInsensitiveContains("SHOTPUT") == true,
           "OCR reads the unambiguous synthetic word, got \(history.records.first { $0.appName == "TextEdit" }?.text ?? "nil")")
    expect(!history.search("shotput").isEmpty, "search finds recognised text")
    expect(history.records.allSatisfy { $0.text != nil }, "every item leaves the OCR queue after one try")

    // Off means nothing is written.
    settings.isEnabled = false
    let beforeOff = history.records.count
    history.add(shot(color: 0x000000, label: "Off"))
    history.waitUntilIdle()
    expect(history.records.count == beforeOff, "history off writes nothing")
    settings.isEnabled = true

    // A delayed write must not land after Clear History.
    history.add(shot(color: 0x444444, label: "Pending"))
    history.clear()
    history.waitUntilIdle()
    RunLoop.main.run(until: Date().addingTimeInterval(0.45))
    expect(history.records.isEmpty, "clearing history drops a write that was still delayed")

    // Flush on quit writes a capture still inside the delay.
    let quitting = shot(color: 0x555555, label: "Quit")
    history.add(quitting)
    history.flushPending()
    expect(history.records.contains { $0.appName == "Quit" }, "flush writes a capture still inside the delay")

    // Deleting a row while its editor is open must not bring it back on Done.
    history.waitUntilIdle()
    if let row = history.records.first(where: { $0.appName == "Quit" }),
       let opened = history.capture(for: row) {
        _ = history.remove([row.id])
        opened.replaceImage(bitmap(width: 40, height: 40) { ctx in
            ctx.setFillColor(rgb(0xFF0000))
            ctx.fill(CGRect(x: 0, y: 0, width: 40, height: 40))
        })
        history.noteEdit(opened)
        history.waitUntilIdle()
        expect(history.records.contains { $0.id == row.id } == false, "Done after delete does not resurrect the history row")
    } else {
        expect(false, "opened the flushed capture for the delete-then-edit check")
    }

    // Hover/context actions follow the record under the pointer.
    history.clear()
    history.add(shot(color: 0x1F6FE5, label: "Alpha"))
    history.waitUntilIdle()
    history.add(shot(color: 0xE5484D, label: "Beta"))
    history.waitUntilIdle()
    let panelModel = HistoryPanelModel()
    panelModel.reload(resetFocus: true)
    if panelModel.items.count >= 2 {
        var newest = panelModel.items[0]
        var older = panelModel.items[1]
        history.setDateForTesting(older.id, newest.date.addingTimeInterval(-2))
        panelModel.reload(resetFocus: true)
        newest = panelModel.items[0]
        older = panelModel.items[1]
        panelModel.click(newest, flags: [])
        expect(panelModel.targets(for: older).map(\.id) == [older.id],
               "hovering another item acts on that item, not the previous selection")
        panelModel.selected = [newest.id, older.id]
        expect(Set(panelModel.targets(for: older).map(\.id)) == Set([newest.id, older.id]),
               "hovering a selected item acts on the whole selection")
        let dragged = panelModel.dragURLs(for: older)
        let draggedNames = Set(dragged.map(\.lastPathComponent))
        let expectedNames = Set([HistoryPanelModel.fileName(for: newest), HistoryPanelModel.fileName(for: older)])
        expect(dragged.count == 2 && draggedNames == expectedNames,
               "dragged files use the same names as other Shotput files, got \(draggedNames.sorted())")
        expect(dragged.allSatisfy { $0.lastPathComponent.contains(newest.id.uuidString) == false && $0.lastPathComponent.contains(older.id.uuidString) == false },
               "a dragged file is not named with a UUID")
    } else {
        expect(false, "two items for the hover and drag checks")
    }

    // Typing always searches, including names that start with E, F or P.
    history.add(shot(color: 0x30A46C, label: "Figma"))
    history.waitUntilIdle()
    expect(history.search("Figma").count == 1, "search finds Figma")
    expect(history.search("Finder").isEmpty, "Finder is not treated as a float shortcut")
    let keyPanel = HistoryPanel.shared
    _ = keyPanel.renderForTesting(query: "", size: HistoryPanel.stripSize)
    if let event = NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
        characters: "F", charactersIgnoringModifiers: "F", isARepeat: false, keyCode: 3
    ) {
        _ = keyPanel.handleForTesting(event)
        expect(keyPanel.model.query == "F", "typing F starts a search instead of floating")
    } else {
        expect(false, "made a key event for F")
    }
    expect(keyPanel.model.focused == keyPanel.model.items.first?.id, "opening focuses the newest item")

    // Render empty, then a filled strip, then a search.
    history.clear()
    let empty = HistoryPanel.shared.renderForTesting(query: "", size: HistoryPanel.stripSize)
    expect(empty != nil, "empty panel renders")

    for i in 0 ..< 8 {
        history.add(shot(color: [0x1F6FE5, 0x30A46C, 0xE5484D, 0xF76B15, 0x8E4EC6, 0xFFC53D, 0x00A0BA, 0xE03694][i], label: i % 2 == 0 ? "Safari" : "Xcode"))
    }
    history.waitUntilIdle()
    RunLoop.main.run(until: Date().addingTimeInterval(0.25))
    let normal = HistoryPanel.shared.renderForTesting(query: "", size: HistoryPanel.stripSize)
    expect(normal != nil, "history panel renders")
    let searching = HistoryPanel.shared.renderForTesting(query: "Safari", size: HistoryPanel.stripSize)
    expect(searching != nil, "searching panel renders")

    if let empty, let normal, let searching {
        let scale: CGFloat = 2
        let width = Int(HistoryPanel.stripSize.width), row = Int(HistoryPanel.stripSize.height), gap = 16
        let canvas = bitmap(width: Int(CGFloat(width) * scale), height: Int(CGFloat(row * 3 + gap * 2) * scale)) { ctx in
            ctx.setFillColor(rgb(0xD8D4CC))
            ctx.fill(CGRect(x: 0, y: 0, width: CGFloat(width) * scale, height: CGFloat(row * 3 + gap * 2) * scale))
            ctx.scaleBy(x: scale, y: scale)
            ctx.draw(normal, in: CGRect(x: 0, y: CGFloat(row * 2 + gap * 2), width: CGFloat(width), height: CGFloat(row)))
            ctx.draw(searching, in: CGRect(x: 0, y: CGFloat(row + gap), width: CGFloat(width), height: CGFloat(row)))
            ctx.draw(empty, in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(row)))
        }
        write(canvas, scale: scale, to: path)
    }

    // Opening with 200 items: first layout should land quickly. Thumbnails decode later.
    history.clear()
    history.setLimitsForTesting(count: 200, bytes: 1_000_000_000)
    for i in 0 ..< 200 {
        history.add(shot(color: 0x1F6FE5 + UInt(i), label: "App\(i % 7)", size: CGSize(width: 160, height: 100)))
    }
    history.waitUntilIdle()
    expect(history.records.count == 200, "200 synthetic captures are kept")
    let open = HistoryPanel.shared.timeOpenForTesting()
    print(String(format: "        %.1f ms to open with 200 items", open * 1000))
    expect(open < 0.25, "opening with 200 items stays interactive, took \(Int(open * 1000)) ms")

    // MARK: Review regressions A–J

    history.clear()
    history.waitUntilIdle()
    settings.searchesText = false
    settings.keep = .forever
    settings.isEnabled = true

    // A. History reuses the live capture, and a stale revision cannot rewrite the row.
    let live = shot(color: 0x1F6FE5, label: "Live")
    let originalPixels = live.image
    history.add(live)
    history.waitUntilIdle()
    if let row = history.records.first, let opened = history.capture(for: row) {
        expect(opened === live, "A: history reuses the live capture")
        opened.replaceImage(bitmap(width: 320, height: 200) { ctx in
            ctx.setFillColor(rgb(0xE5484D))
            ctx.fill(CGRect(x: 0, y: 0, width: 320, height: 200))
        })
        history.noteEdit(opened)
        history.waitUntilIdle()
        let redacted = history.pngData(for: row)
        let stale = Capture(image: originalPixels, scale: 2)
        stale.historyID = row.id
        stale.historyRevision = 0
        history.noteEdit(stale)
        history.waitUntilIdle()
        expect(history.records.first.flatMap { history.pngData(for: $0) } == redacted,
               "A: a stale capture cannot rewrite the redacted history row")
        expect(pixel(history.records.first.flatMap { history.pngData(for: $0) }) == 0xE5484D,
               "A: the history PNG stays the redacted picture")
    } else {
        expect(false, "A: opened the live capture")
    }

    // B. Secrets leave with the edit: OCR, thumbnail, and a failed rewrite.
    history.clear()
    history.waitUntilIdle()
    let secretShot = bitmap(width: 900, height: 220) { ctx in
        ctx.setFillColor(rgb(0xFFFFFF))
        ctx.fill(CGRect(x: 0, y: 0, width: 900, height: 220))
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 72, nil)
        let attrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: CGColor(gray: 0, alpha: 1),
        ]
        let attributed = CFAttributedStringCreate(nil, "SECRETWORD" as CFString, attrs as CFDictionary)!
        let line = CTLineCreateWithAttributedString(attributed)
        ctx.textPosition = CGPoint(x: 48, y: 80)
        CTLineDraw(line, ctx)
    }
    let secret = Capture(image: secretShot, scale: 1)
    secret.appName = "Secrets"
    history.add(secret)
    history.waitUntilIdle()
    settings.searchesText = true
    history.finishOCRForTesting()
    expect(history.records.first?.text?.localizedCaseInsensitiveContains("SECRETWORD") == true,
           "B: OCR stored the synthetic secret before the edit")
    if let row = history.records.first {
        HistoryThumbnails.shared.load(row) { _ in }
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        expect(HistoryThumbnails.shared.image(for: row) != nil, "B: the thumbnail was cached")
        secret.replaceImage(bitmap(width: 900, height: 220) { ctx in
            ctx.setFillColor(rgb(0x111111))
            ctx.fill(CGRect(x: 0, y: 0, width: 900, height: 220))
        })
        history.noteEdit(secret)
        expect(history.records.first?.text == nil, "B: the edit clears recognised text in the same update")
        expect(HistoryThumbnails.shared.image(for: row) == nil, "B: the edit drops the cached thumbnail")
        history.waitUntilIdle()
        settings.searchesText = false
        history.runOCRForTesting()
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        expect(history.records.first?.text?.localizedCaseInsensitiveContains("SECRETWORD") != true,
               "B: OCR started around a redaction cannot write the old text back")
        history.resetOCRForTesting()
        settings.searchesText = true
        history.runOCRForTesting()
        let deadline = Date().addingTimeInterval(3)
        while history.records.first?.text == nil, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        expect(history.records.first?.text?.localizedCaseInsensitiveContains("SECRETWORD") != true,
               "B: OCR after the edit reads the redacted picture")
    } else {
        expect(false, "B: kept the secret capture")
    }

    history.clear()
    history.waitUntilIdle()
    let doomed = shot(color: 0xABCDEF, label: "FailWrite")
    history.add(doomed)
    history.waitUntilIdle()
    if let row = history.records.first {
        doomed.replaceImage(bitmap(width: 40, height: 40) { ctx in
            ctx.setFillColor(rgb(0xFF0000))
            ctx.fill(CGRect(x: 0, y: 0, width: 40, height: 40))
        })
        history.failNextWriteForTesting()
        history.noteEdit(doomed)
        history.waitUntilIdle()
        expect(history.records.contains { $0.id == row.id } == false, "B: a failed rewrite drops the row")
        expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("\(row.id.uuidString).png").path) == false,
               "B: a failed rewrite deletes the original PNG")
        expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("\(row.id.uuidString).jpg").path) == false,
               "B: a failed rewrite deletes the original thumbnail")
    } else {
        expect(false, "B: kept the capture for the failed-write check")
    }

    // Redacted after the first save reached the disk but before the main thread heard of it.
    history.clear()
    history.waitUntilIdle()
    let early = shot(color: 0xFF0000, label: "Early")
    history.add(early)
    Thread.sleep(forTimeInterval: 0.8)
    early.replaceImage(bitmap(width: 40, height: 40) { ctx in
        ctx.setFillColor(rgb(0x000000))
        ctx.fill(CGRect(x: 0, y: 0, width: 40, height: 40))
    })
    history.noteEdit(early)
    history.waitUntilIdle()
    if let row = history.records.first {
        expect(pixel(try? Data(contentsOf: history.pngURL(for: row))) == 0x000000, "B: an edit straight after the capture reaches history")
        // A deleted capture leaves no copy in the temporary folder, and undo still works.
        func leftovers() -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? [])
                .filter { $0.hasPrefix("shotput-history-undo") }
        }
        let old = Set(leftovers())
        let undo = history.remove([row.id])
        history.waitUntilIdle()
        expect(Set(leftovers()) == old, "F: deleting leaves no copy behind")
        if let undo { history.undo(undo) }
        history.waitUntilIdle()
        expect(pixel(try? Data(contentsOf: history.pngURL(for: row))) == 0x000000, "F: and undo brings it back")
    } else {
        expect(false, "B: kept the capture edited early")
    }

    // C. Reset leaves history, keep and text search exactly as they are.
    history.clear()
    history.waitUntilIdle()
    history.add(shot(color: 0x222222, label: "Kept"))
    history.waitUntilIdle()
    if let old = history.records.first {
        history.setDateForTesting(old.id, Date().addingTimeInterval(-8 * 24 * 60 * 60))
    }
    settings.keep = .forever
    settings.isEnabled = false
    settings.searchesText = false
    Settings.shared.resetToDefaults()
    expect(settings.keep == .forever, "C: reset leaves keep as it was")
    expect(settings.isEnabled == false, "C: reset leaves history off")
    expect(settings.searchesText == false, "C: reset leaves text search off")
    history.waitUntilIdle()
    expect(history.records.contains { $0.appName == "Kept" }, "C: reset does not prune older history")
    settings.isEnabled = true
    settings.keep = .forever
    settings.searchesText = false

    // D. The store lives in Shotput/History and only deletes files it named.
    expect(CaptureHistory.defaultDirectory.path.hasSuffix("/Shotput/History")
           || CaptureHistory.defaultDirectory.path.hasSuffix("/Shotput/History/"),
           "D: history is stored in Application Support/Shotput/History")
    history.clear()
    history.waitUntilIdle()
    history.add(shot(color: 0x333333, label: "Owned"))
    history.waitUntilIdle()
    let strayDir = folder.appendingPathComponent("NotOurs", isDirectory: true)
    try? FileManager.default.createDirectory(at: strayDir, withIntermediateDirectories: true)
    try? Data("keep".utf8).write(to: folder.appendingPathComponent("notes.txt"))
    let fakeDir = folder.appendingPathComponent("\(UUID().uuidString).png", isDirectory: true)
    try? FileManager.default.createDirectory(at: fakeDir, withIntermediateDirectories: true)
    let orphan = UUID()
    try? Data("orphan".utf8).write(to: folder.appendingPathComponent("\(orphan.uuidString).png"))
    history.reloadFromDisk()
    expect(FileManager.default.fileExists(atPath: strayDir.path), "D: cleanup leaves an unknown directory")
    expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("notes.txt").path), "D: cleanup leaves an unknown file")
    expect(FileManager.default.fileExists(atPath: fakeDir.path), "D: cleanup leaves a directory named like a PNG")
    expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("\(orphan.uuidString).png").path) == false,
           "D: cleanup removes an orphan PNG the store would have named")
    history.clear()
    history.waitUntilIdle()
    expect(FileManager.default.fileExists(atPath: strayDir.path), "D: clear leaves an unknown directory")
    expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("notes.txt").path), "D: clear leaves an unknown file")

    // E. A write that finishes on disk cannot restore rows after Clear.
    history.add(shot(color: 0x444444, label: "Race"))
    let raceDeadline = Date().addingTimeInterval(2)
    var sawPNG = false
    while Date() < raceDeadline {
        let pngs = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey])) ?? [])
            .filter { url in
                url.pathExtension == "png" && ((try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true)
            }
        if !pngs.isEmpty, history.records.isEmpty { sawPNG = true; break }
        Thread.sleep(forTimeInterval: 0.01)
    }
    expect(sawPNG, "E: the PNG landed before the main-thread callback")
    history.clear()
    RunLoop.main.run(until: Date().addingTimeInterval(0.5))
    expect(history.records.isEmpty, "E: clear after the disk write still keeps memory empty")

    history.add(shot(color: 0x555555, label: "Reload"))
    history.waitUntilIdle()
    history.start()
    history.clear()
    history.waitUntilReady()
    RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    expect(history.records.isEmpty, "E: a late first load cannot restore rows after Clear")

    // F. Drag clones go on edit, delete and clear, but not during the drag.
    history.clear()
    history.waitUntilIdle()
    let draggedShot = shot(color: 0x666666, label: "Drag")
    history.add(draggedShot)
    history.waitUntilIdle()
    if let row = history.records.first {
        _ = HistoryPanelModel.cloneForDrag(row)
        let clone = HistoryDragClones.folder(for: row.id)
        expect(FileManager.default.fileExists(atPath: clone.path), "F: a drag clone is written")
        HistoryDragClones.begin([row.id])
        HistoryDragClones.discard([row.id])
        expect(FileManager.default.fileExists(atPath: clone.path), "F: a clone stays while that drag is in progress")
        HistoryDragClones.end([row.id])
        expect(FileManager.default.fileExists(atPath: clone.path) == false, "F: the clone goes once the drag ends after discard")
        _ = HistoryPanelModel.cloneForDrag(row)
        draggedShot.replaceImage(bitmap(width: 40, height: 40) { ctx in
            ctx.setFillColor(rgb(0x000000))
            ctx.fill(CGRect(x: 0, y: 0, width: 40, height: 40))
        })
        history.noteEdit(draggedShot)
        expect(FileManager.default.fileExists(atPath: clone.path) == false, "F: an edit removes the drag clone")
        history.waitUntilIdle()
        if let again = history.records.first {
            _ = HistoryPanelModel.cloneForDrag(again)
            _ = history.remove([again.id])
            expect(FileManager.default.fileExists(atPath: HistoryDragClones.folder(for: again.id).path) == false,
                   "F: delete removes the drag clone")
        }
        history.add(shot(color: 0x777777, label: "ClearDrag"))
        history.waitUntilIdle()
        if let last = history.records.first {
            _ = HistoryPanelModel.cloneForDrag(last)
            history.clear()
            expect(FileManager.default.fileExists(atPath: HistoryDragClones.folder(for: last.id).path) == false,
                   "F: clear removes the drag clone")
        }
    } else {
        expect(false, "F: kept a capture to drag")
    }

    // G. ⌘P pins each selected id once. Other selection actions must not expand twice either.
    history.clear()
    history.waitUntilIdle()
    history.add(shot(color: 0x1F6FE5, label: "PinA"))
    history.waitUntilIdle()
    history.add(shot(color: 0xE5484D, label: "PinB"))
    history.waitUntilIdle()
    let pinModel = HistoryPanelModel()
    pinModel.reload(resetFocus: true)
    if pinModel.items.count >= 2 {
        pinModel.selected = Set(pinModel.items.prefix(2).map(\.id))
        HistoryPanelModel.pinWithoutStoreForTesting = true
        HistoryPanelModel.pinnedIDsForTesting = []
        pinModel.pinSelected()
        expect(HistoryPanelModel.pinnedIDsForTesting.count == 2, "G: ⌘P pins each selected id once, got \(HistoryPanelModel.pinnedIDsForTesting.count)")
        expect(Set(HistoryPanelModel.pinnedIDsForTesting) == pinModel.selected, "G: ⌘P pins the selection, not a multiple of it")
        HistoryPanelModel.pinnedIDsForTesting = []
        pinModel.pin(pinModel.items[0])
        expect(HistoryPanelModel.pinnedIDsForTesting.count == 2, "G: pinning one selected item still pins the whole selection")
        HistoryPanelModel.pinWithoutStoreForTesting = false
        expect(pinModel.selectedRecords.count == 2, "G: copy and delete still see two selected records")
    } else {
        expect(false, "G: two items to pin")
    }

    // H. add() never waits on the store queue.
    history.clear()
    history.waitUntilIdle()
    history.blockStoreForTesting(0.2)
    let addBegan = CFAbsoluteTimeGetCurrent()
    history.add(shot(color: 0x888888, label: "Hot"))
    let addElapsed = CFAbsoluteTimeGetCurrent() - addBegan
    print(String(format: "        %.2f ms for add() while the store queue was busy", addElapsed * 1000))
    expect(addElapsed < 0.005, "H: add() returns without waiting on the store queue, took \(Int(addElapsed * 1000)) ms")
    history.waitUntilIdle()
    if let row = history.records.first {
        let removeBegan = CFAbsoluteTimeGetCurrent()
        _ = history.remove([row.id])
        let removeElapsed = CFAbsoluteTimeGetCurrent() - removeBegan
        print(String(format: "        %.2f ms for remove() on the main thread", removeElapsed * 1000))
        expect(removeElapsed < 0.02, "H: remove() does not read files on the main thread, took \(Int(removeElapsed * 1000)) ms")
        history.waitUntilIdle()
    }

    // I. Mouse-down on a selected item keeps the multi-selection until mouse-up without a drag.
    history.clear()
    history.waitUntilIdle()
    history.add(shot(color: 0x1F6FE5, label: "SelA"))
    history.waitUntilIdle()
    history.add(shot(color: 0xE5484D, label: "SelB"))
    history.waitUntilIdle()
    let selectModel = HistoryPanelModel()
    selectModel.reload(resetFocus: true)
    if selectModel.items.count >= 2 {
        let a = selectModel.items[0]
        let b = selectModel.items[1]
        selectModel.selected = [a.id, b.id]
        selectModel.press(a, flags: [])
        expect(selectModel.selected == [a.id, b.id], "I: mouse-down on a selected item keeps the multi-selection")
        selectModel.release(a, dragged: true, flags: [])
        expect(selectModel.selected == [a.id, b.id], "I: a drag keeps the multi-selection")
        selectModel.press(a, flags: [])
        selectModel.release(a, dragged: false, flags: [])
        expect(selectModel.selected == [a.id], "I: mouse-up without a drag collapses to the clicked item")
    } else {
        expect(false, "I: two items to select")
    }

    // J. A pruned or rejected write leaves no pending capture behind.
    history.clear()
    history.waitUntilIdle()
    history.setLimitsForTesting(count: 0, bytes: 1_000_000_000)
    history.add(shot(color: 0x999999, label: "Pruned"))
    history.waitUntilIdle()
    expect(history.pendingCountForTesting == 0, "J: an immediately pruned write leaves no pending capture")
    history.setLimitsForTesting(count: 200, bytes: 1_000_000_000)
    history.add(shot(color: 0xAAAAAA, label: "Gone"))
    history.clear()
    history.waitUntilIdle()
    RunLoop.main.run(until: Date().addingTimeInterval(0.45))
    expect(history.pendingCountForTesting == 0, "J: a write rejected by Clear leaves no pending capture")

    expect(fingerprint(CaptureHistory.defaultDirectory) == defaultBefore,
           "the default history folder is unchanged after the harness")
    expect(fingerprint(CaptureHistory.legacyDirectory) == legacyBefore,
           "the old history folder is unchanged after the harness")

    print(failures == 0 ? "all checks passed" : "\(failures) check(s) failed")
    if failures > 0 { exit(1) }
}
