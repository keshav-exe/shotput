import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// The history strip: a glass panel at the foot of the display under the pointer. It takes keys
/// without bringing Shotput forward, so Return copies and ⌘V in the previous app just works.
@MainActor
final class HistoryPanel {
    static let shared = HistoryPanel()

    private var panel: HistoryKeyPanel?
    private var outsideClicks: Any?
    private(set) var model = HistoryPanelModel()
    private var preview: NSPanel?

    var isOpen: Bool { panel != nil }

    static let stripSize = CGSize(width: 1100, height: 268)

    func toggle() {
        panel == nil ? show() : close()
    }

    func show() {
        guard panel == nil else { return }
        model = HistoryPanelModel()
        model.reload(resetFocus: true)
        let host = NSHostingView(rootView: HistoryStripView(model: model, panel: self))
        host.sizingOptions = []
        let screen = NSScreen.underMouse ?? NSScreen.screens[0]
        let visible = screen.visibleFrame
        let width = min(visible.width - 48, Self.stripSize.width)
        let height = Self.stripSize.height
        let frame = CGRect(x: visible.midX - width / 2, y: visible.minY + 22, width: width, height: height)

        let panel = HistoryKeyPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.contentView = host
        panel.onKey = { [weak self] event in self?.handle(event) ?? false }
        panel.onResignKey = { [weak self] in
            DispatchQueue.main.async {
                guard self?.panel === panel, NSApp.keyWindow == nil else { return }
                panel.makeKey()
            }
        }
        outsideClicks = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        }
        self.panel = panel

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        panel.alphaValue = 0
        panel.setFrame(reduceMotion ? frame : frame.offsetBy(dx: 0, dy: -12), display: false)
        panel.makeKeyAndOrderFront(nil)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = reduceMotion ? 0.08 : 0.22
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1)
            panel.animator().alphaValue = 1
            panel.animator().setFrame(frame, display: true)
        }
        panel.makeFirstResponder(host)
    }

    func close() {
        closePreview()
        guard let panel else { return }
        self.panel = nil
        panel.onResignKey = nil
        if let outsideClicks { NSEvent.removeMonitor(outsideClicks) }
        outsideClicks = nil
        HistoryThumbnails.shared.removeAll()
        model.undo = nil
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = reduceMotion ? 0 : 0.12
            panel.animator().alphaValue = 0
        }, completionHandler: {
            panel.orderOut(nil)
        })
    }

    /// Offscreen render for the development harness. The window is never ordered front.
    func renderForTesting(query: String, size: CGSize) -> CGImage? {
        model = HistoryPanelModel()
        model.query = query
        model.reload(resetFocus: true)
        let host = NSHostingView(rootView: HistoryStripView(model: model, panel: self).frame(width: size.width, height: size.height))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.frame = CGRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
        host.cacheDisplay(in: host.bounds, to: rep)
        HistoryThumbnails.shared.removeAll()
        return rep.cgImage
    }

    /// Time from show() until the strip has laid out, with the window ordered front then closed.
    func timeOpenForTesting() -> TimeInterval {
        let began = CFAbsoluteTimeGetCurrent()
        show()
        panel?.contentView?.layoutSubtreeIfNeeded()
        panel?.displayIfNeeded()
        let elapsed = CFAbsoluteTimeGetCurrent() - began
        close()
        return elapsed
    }

    /// Feeds a key as the open panel would. Tests only.
    @discardableResult
    func handleForTesting(_ event: NSEvent) -> Bool { handle(event) }

    // MARK: Keys

    /// Typing always searches. Actions use Return, Space, Delete, and ⌘-chords so names like
    /// Figma and Finder are never stolen.
    private func handle(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let command = flags.contains(.command)
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""

        if event.keyCode == 53 { // Esc
            if preview != nil { closePreview(); return true }
            if !model.query.isEmpty { model.query = ""; model.reload(); return true }
            close()
            return true
        }
        if command, event.keyCode == 6 { // ⌘Z
            model.undoLast()
            return true
        }
        if command, chars == "c" { model.copySelected(); return true }
        if command, chars == "s" { model.saveSelected(); return true }
        if command, chars == "f" { model.floatSelected(); close(); return true }
        if command, chars == "p" { model.pinSelected(); return true }
        if command, event.keyCode == 36 || event.keyCode == 76 { model.editSelected(); close(); return true }

        if event.keyCode == 36 || event.keyCode == 76 { // Return
            // Close first so the previous app has focus; the clipboard fills right after.
            let records = model.selectedRecords
            close()
            HistoryPanelModel.copy(records)
            return true
        }
        if event.keyCode == 123 { model.move(-1, extend: flags.contains(.shift)); return true }
        if event.keyCode == 124 { model.move(1, extend: flags.contains(.shift)); return true }
        if event.keyCode == 51 || event.keyCode == 117 { // Delete
            if !model.query.isEmpty {
                model.query.removeLast()
                model.reload()
                return true
            }
            model.removeSelected()
            return true
        }

        if model.query.isEmpty, !command, chars == " " {
            togglePreview()
            return true
        }

        // Printable characters always go into the search field.
        if !command, !flags.contains(.control), let text = event.characters,
           text.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.union(.whitespaces).union(.punctuationCharacters).contains($0) || $0 == " " }) {
            model.query.append(contentsOf: event.characters ?? "")
            model.reload()
            return true
        }
        return false
    }

    func togglePreview() {
        if preview != nil { closePreview(); return }
        guard let record = model.focusedRecord else { return }
        CaptureHistory.shared.pngDataAsync(for: [record]) { [weak self] data in
            guard let self, let png = data.first ?? nil,
                  let source = CGImageSourceCreateWithData(png as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return }
            let screen = NSScreen.underMouse ?? NSScreen.screens[0]
            var size = record.pointSize
            let limit = CGSize(width: screen.visibleFrame.width * 0.7, height: screen.visibleFrame.height * 0.7)
            let fit = min(1, limit.width / max(size.width, 1), limit.height / max(size.height, 1))
            size = CGSize(width: (size.width * fit).rounded(), height: (size.height * fit).rounded())
            let frame = CGRect(
                x: screen.visibleFrame.midX - size.width / 2,
                y: screen.visibleFrame.midY - size.height / 2,
                width: size.width, height: size.height
            )
            let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.level = .statusBar
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            let view = NSImageView(frame: CGRect(origin: .zero, size: size))
            view.image = NSImage(cgImage: image, size: size)
            view.imageScaling = .scaleProportionallyUpOrDown
            view.wantsLayer = true
            view.layer?.cornerRadius = 10
            view.layer?.masksToBounds = true
            panel.contentView = view
            panel.setAccessibilityLabel(L("Capture preview"))
            self.preview = panel
            panel.orderFrontRegardless()
        }
    }

    private func closePreview() {
        preview?.orderOut(nil)
        preview = nil
    }
}

final class HistoryKeyPanel: NSPanel {
    var onKey: ((NSEvent) -> Bool)?
    var onResignKey: (() -> Void)?

    override var canBecomeKey: Bool { true }

    override func keyDown(with event: NSEvent) {
        if onKey?(event) != true { super.keyDown(with: event) }
    }

    override func cancelOperation(_ sender: Any?) {
        if let event = NSApp.currentEvent, onKey?(event) == true { return }
        super.cancelOperation(sender)
    }

    override func resignKey() {
        super.resignKey()
        onResignKey?()
    }
}

// MARK: Model

@MainActor
final class HistoryPanelModel: ObservableObject {
    @Published var query = ""
    @Published var items: [HistoryRecord] = []
    @Published var selected: Set<UUID> = []
    @Published var focused: UUID?
    @Published var hover: UUID?
    var undo: HistoryUndo?
    private var anchor: UUID?

    var focusedRecord: HistoryRecord? {
        items.first { $0.id == focused } ?? items.first
    }

    var selectedRecords: [HistoryRecord] {
        let picked = items.filter { selected.contains($0.id) }
        if !picked.isEmpty { return picked }
        if let focusedRecord { return [focusedRecord] }
        return []
    }

    /// Hover and the context menu act on the record under the pointer, or the whole selection
    /// when that record is part of it.
    func targets(for record: HistoryRecord) -> [HistoryRecord] {
        if selected.contains(record.id), selected.count > 1 {
            return items.filter { selected.contains($0.id) }
        }
        return [record]
    }

    func reload(resetFocus: Bool = false) {
        items = CaptureHistory.shared.search(query)
        if resetFocus || focused == nil || !items.contains(where: { $0.id == focused }) {
            focused = items.first?.id
            selected = focused.map { [$0] } ?? []
            anchor = focused
        } else {
            selected = selected.filter { id in items.contains { $0.id == id } }
            if selected.isEmpty, let focused { selected = [focused] }
        }
    }

    func move(_ step: Int, extend: Bool) {
        guard !items.isEmpty else { return }
        let index = items.firstIndex { $0.id == focused } ?? 0
        let next = min(max(index + step, 0), items.count - 1)
        focused = items[next].id
        if extend, let anchor, let a = items.firstIndex(where: { $0.id == anchor }) {
            let range = min(a, next) ... max(a, next)
            selected = Set(items[range].map(\.id))
        } else {
            selected = [items[next].id]
            anchor = items[next].id
        }
    }

    /// Mouse-down on a selected item keeps a multi-selection so a drag can take all of it.
    func press(_ record: HistoryRecord, flags: NSEvent.ModifierFlags) {
        focused = record.id
        if flags.contains(.command) || flags.contains(.shift) {
            click(record, flags: flags)
            return
        }
        if selected.contains(record.id), selected.count > 1 { return }
        click(record, flags: flags)
    }

    /// Collapse to the clicked item only when the press did not become a drag.
    func release(_ record: HistoryRecord, dragged: Bool, flags: NSEvent.ModifierFlags) {
        guard !dragged, !flags.contains(.command), !flags.contains(.shift) else { return }
        if selected.count > 1, selected.contains(record.id) {
            click(record, flags: [])
        }
    }

    func click(_ record: HistoryRecord, flags: NSEvent.ModifierFlags) {
        focused = record.id
        if flags.contains(.command) {
            if selected.contains(record.id) { selected.remove(record.id) } else { selected.insert(record.id) }
            if selected.isEmpty { selected = [record.id] }
        } else if flags.contains(.shift), let anchor, let a = items.firstIndex(where: { $0.id == anchor }),
                  let b = items.firstIndex(where: { $0.id == record.id }) {
            selected = Set(items[min(a, b) ... max(a, b)].map(\.id))
        } else {
            selected = [record.id]
            anchor = record.id
        }
    }

    func copySelected() { Self.copy(selectedRecords) }

    func copy(_ record: HistoryRecord) { Self.copy(targets(for: record)) }

    static func copy(_ records: [HistoryRecord]) {
        guard !records.isEmpty else { return }
        CaptureHistory.shared.pngDataAsync(for: records) { data in
            let blobs = data.compactMap { $0 }
            guard !blobs.isEmpty else { return }
            if blobs.count == 1 {
                Output.copyToClipboard(blobs[0])
                return
            }
            let items = blobs.map { png -> NSPasteboardItem in
                let item = NSPasteboardItem()
                item.setData(png, forType: .png)
                return item
            }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects(items)
        }
    }

    func editSelected() {
        guard let record = focusedRecord else { return }
        edit(record)
    }

    func edit(_ record: HistoryRecord) {
        CaptureHistory.shared.loadCapture(for: record) { EditorManager.shared.open($0) }
    }

    func floatSelected() {
        guard let record = focusedRecord else { return }
        float(record)
    }

    func float(_ record: HistoryRecord) {
        CaptureHistory.shared.loadCapture(for: record) { FloatingShots.shared.float($0) }
    }

    /// Tests count pins without writing the real pin store.
    static var pinWithoutStoreForTesting = false
    static var pinnedIDsForTesting: [UUID] = []

    func pinSelected() {
        var seen: Set<UUID> = []
        for record in selectedRecords where seen.insert(record.id).inserted {
            pinOnce(record)
        }
    }

    func pin(_ record: HistoryRecord) {
        for item in targets(for: record) { pinOnce(item) }
    }

    private func pinOnce(_ item: HistoryRecord) {
        if Self.pinWithoutStoreForTesting {
            Self.pinnedIDsForTesting.append(item.id)
            return
        }
        CaptureHistory.shared.loadCapture(for: item) { _ = PinStore.shared.pin($0) }
    }

    func saveSelected() {
        guard let record = focusedRecord else { return }
        save(record)
    }

    func save(_ record: HistoryRecord) {
        CaptureHistory.shared.pngDataAsync(for: [record]) { data in
            guard let png = data.first ?? nil else { return }
            Output.save(SavedImage(data: png, name: Self.fileName(for: record), type: .png), relativeTo: nil) { _ in }
        }
    }

    func removeSelected() {
        let ids = selectedRecords.map(\.id)
        undo = CaptureHistory.shared.remove(ids)
        HistoryDragClones.discard(ids)
        reload()
    }

    func remove(_ record: HistoryRecord) {
        let ids = targets(for: record).map(\.id)
        undo = CaptureHistory.shared.remove(ids)
        HistoryDragClones.discard(ids)
        reload()
    }

    func undoLast() {
        guard let undo else { return }
        CaptureHistory.shared.undo(undo)
        self.undo = nil
        reload()
    }

    /// APFS clone into the captures temp folder, named like any other Shotput file.
    func dragURLs(for record: HistoryRecord) -> [URL] {
        targets(for: record).compactMap { Self.cloneForDrag($0) }
    }

    func dragURLs() -> [URL] {
        selectedRecords.compactMap { Self.cloneForDrag($0) }
    }

    static func cloneForDrag(_ record: HistoryRecord) -> URL? {
        let source = CaptureHistory.shared.pngURL(for: record)
        try? FileManager.default.createDirectory(at: Output.temporaryDirectory, withIntermediateDirectories: true)
        let folder = HistoryDragClones.folder(for: record.id)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let dest = folder.appendingPathComponent(fileName(for: record))
        try? FileManager.default.removeItem(at: dest)
        do {
            try FileManager.default.copyItem(at: source, to: dest)
            return dest
        } catch {
            return nil
        }
    }

    static func fileName(for record: HistoryRecord) -> String {
        let template = UserDefaults.standard.string(forKey: Settings.Key.filenameTemplate) ?? Settings.defaultTemplate
        return "\(ImageCoding.fileName(template: template, date: record.date, appName: record.appName)).png"
    }
}

// MARK: Thumbnails

/// Decoded strip thumbnails, bounded, and dropped when the panel closes.
@MainActor
final class HistoryThumbnails {
    static let shared = HistoryThumbnails()
    private let cache = NSCache<NSString, CGImageBox>()
    private let lock = NSLock()
    private var inflight: Set<UUID> = []

    private init() {
        cache.countLimit = 80
        cache.totalCostLimit = 32 * 1024 * 1024
    }

    /// Bumped when a row is rewritten so an in-flight decode cannot put the old picture back.
    private var epochs: [UUID: Int] = [:]

    func image(for record: HistoryRecord) -> CGImage? {
        cache.object(forKey: record.id.uuidString as NSString)?.image
    }

    func load(_ record: HistoryRecord, completion: @escaping @MainActor (CGImage?) -> Void) {
        if let cached = image(for: record) {
            Task { @MainActor in completion(cached) }
            return
        }
        lock.lock()
        let already = inflight.contains(record.id)
        if !already { inflight.insert(record.id) }
        let epoch = epochs[record.id, default: 0]
        lock.unlock()
        guard !already else { return }
        let url = CaptureHistory.shared.thumbnailURL(for: record)
        let fallback = CaptureHistory.shared.pngURL(for: record)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let image = HistoryStore.decodeThumbnail(at: url, maxPixels: 480)
                ?? HistoryStore.decodeThumbnail(at: fallback, maxPixels: 480)
            self?.lock.lock()
            let current = self?.epochs[record.id, default: 0] ?? 0
            self?.inflight.remove(record.id)
            self?.lock.unlock()
            guard current == epoch else {
                DispatchQueue.main.async { MainActor.assumeIsolated { completion(nil) } }
                return
            }
            if let image {
                let box = CGImageBox(image)
                self?.cache.setObject(box, forKey: record.id.uuidString as NSString, cost: image.width * image.height * 4)
            }
            DispatchQueue.main.async { MainActor.assumeIsolated { completion(image) } }
        }
    }

    func drop(_ id: UUID) {
        cache.removeObject(forKey: id.uuidString as NSString)
        lock.lock()
        epochs[id, default: 0] += 1
        inflight.remove(id)
        lock.unlock()
    }

    func removeAll() {
        cache.removeAllObjects()
        lock.lock()
        inflight.removeAll()
        lock.unlock()
    }
}

private final class CGImageBox: NSObject {
    let image: CGImage
    init(_ image: CGImage) { self.image = image }
}

// MARK: View

struct HistoryStripView: View {
    @ObservedObject var model: HistoryPanelModel
    var panel: HistoryPanel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            if model.items.isEmpty {
                empty
            } else {
                strip
            }
            footer
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .glassEffect(.regular, in: .rect(cornerRadius: 22, style: .continuous))
        .padding(10)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L("Capture history"))
        .onReceive(NotificationCenter.default.publisher(for: CaptureHistory.didChange)) { _ in
            model.reload()
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(model.query.isEmpty ? L("Type to search captures") : model.query)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(model.query.isEmpty ? .tertiary : .primary)
                .lineLimit(1)
                .accessibilityLabel(L("Search captures"))
                .accessibilityValue(model.query)
            Spacer()
            if model.selected.count > 1 {
                Text(String(format: L("%d selected"), model.selected.count))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 6)
    }

    private var footer: some View {
        HStack(spacing: 14) {
            Text(L("↩ Copy"))
            Text(L("⌘↩ Annotate"))
            Text(L("Space Preview"))
            Spacer()
        }
        .font(.system(size: 11))
        .foregroundStyle(.tertiary)
        .padding(.horizontal, 6)
        .accessibilityHidden(true)
    }

    private var empty: some View {
        VStack(spacing: 6) {
            Spacer()
            Text(model.query.isEmpty ? L("No captures yet") : L("No captures match"))
                .font(.system(size: 13, weight: .semibold))
            Text(model.query.isEmpty
                 ? L("Take a screenshot and it will show up here.")
                 : L("Try an app name, a day, or words from the capture."))
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    private var strip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 12) {
                    ForEach(model.items) { record in
                        HistoryItemView(record: record, model: model, panel: panel)
                            .id(record.id)
                    }
                }
                .padding(.horizontal, 6)
                // Room so a hovered item can scale up without clipping its top edge.
                .padding(.vertical, 8)
            }
            .onAppear {
                if let id = model.items.first?.id {
                    proxy.scrollTo(id, anchor: .leading)
                }
            }
            .onChange(of: model.focused) { _, id in
                guard let id else { return }
                withAnimation(reduceMotion ? nil : .spring(duration: 0.28, bounce: 0.18)) {
                    proxy.scrollTo(id, anchor: id == model.items.first?.id ? .leading : .center)
                }
            }
        }
    }
}

private struct HistoryItemView: View {
    let record: HistoryRecord
    @ObservedObject var model: HistoryPanelModel
    var panel: HistoryPanel
    @State private var image: CGImage?
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let thumb = CGSize(width: 208, height: 130)
    /// Same smoked fill as the preview dock, so white icons read on a light capture.
    private static let smoke = Color(nsColor: NSColor(hex: 0x191917, alpha: 0.58))

    private var selected: Bool { model.selected.contains(record.id) }
    private var focused: Bool { model.focused == record.id }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ZStack(alignment: .bottom) {
                thumbnail
                HistoryDragHandle(record: record, model: model, panel: panel)
                if hovering || focused {
                    hoverBar
                        .transition(.opacity)
                }
            }
            .frame(width: Self.thumb.width, height: Self.thumb.height)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.12), lineWidth: selected ? 2 : 0.5)
            }
            .scaleEffect(hovering && !reduceMotion ? 1.03 : 1)
            .animation(reduceMotion ? nil : .spring(duration: 0.22, bounce: 0.28), value: hovering)

            Text(CaptureHistory.caption(for: record))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(String(format: L("%d × %d px"), record.pixelWidth, record.pixelHeight))
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
                .monospacedDigit()
        }
        .frame(width: Self.thumb.width)
        .contentShape(Rectangle())
        .onHover {
            hovering = $0
            model.hover = $0 ? record.id : (model.hover == record.id ? nil : model.hover)
        }
        .onTapGesture(count: 2) {
            model.edit(record)
            panel.close()
        }
        .onTapGesture {
            model.click(record, flags: NSEvent.modifierFlags)
        }
        .contextMenu { menu }
        .help(L("↩ copies, ⌘↩ annotates, Space previews"))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityAction(named: L("Copy")) { model.copy(record) }
        .onAppear { loadThumb() }
    }

    @ViewBuilder
    private var thumbnail: some View {
        let ratio = CGFloat(record.pixelWidth) / max(CGFloat(record.pixelHeight), 1)
        let fit = ratio > 2.4 || ratio < 0.45
        ZStack {
            Rectangle().fill(Color.primary.opacity(0.06))
            if let image {
                Image(decorative: image, scale: 2)
                    .resizable()
                    .aspectRatio(contentMode: fit ? .fit : .fill)
                    .frame(width: Self.thumb.width, height: Self.thumb.height)
            }
        }
    }

    private var hoverBar: some View {
        HStack(spacing: 2) {
            hoverButton(.copy, L("Copy  ⌘C")) { model.copy(record) }
            hoverButton(.annotate, L("Annotate  ⌘↩")) { model.edit(record); panel.close() }
            hoverButton(.float, L("Float  ⌘F")) { model.float(record); panel.close() }
            hoverButton(.pin, L("Pin  ⌘P")) { model.pin(record) }
        }
        .padding(4)
        .background(Self.smoke, in: Capsule())
        .glassEffect(.regular, in: .capsule)
        .padding(8)
    }

    private func hoverButton(_ icon: Icon, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon.rawValue)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }

    @ViewBuilder
    private var menu: some View {
        Button(L("Copy")) { model.copy(record) }
        Button(L("Annotate")) { model.edit(record); panel.close() }
        Button(L("Save…")) { model.save(record) }
        Button(L("Float on screen")) { model.float(record); panel.close() }
        Button(L("Pin")) { model.pin(record) }
        Divider()
        Button(L("Delete")) { model.remove(record) }
    }

    private var accessibilityText: String {
        let size = String(format: L("%d × %d px"), record.pixelWidth, record.pixelHeight)
        return "\(CaptureHistory.caption(for: record)), \(size)"
    }

    private func loadThumb() {
        if let cached = HistoryThumbnails.shared.image(for: record) {
            image = cached
            return
        }
        HistoryThumbnails.shared.load(record) { decoded in
            image = decoded
        }
    }
}

/// AppKit drag so several selected captures leave as separate PNG files.
private struct HistoryDragHandle: NSViewRepresentable {
    let record: HistoryRecord
    @ObservedObject var model: HistoryPanelModel
    var panel: HistoryPanel

    func makeNSView(context: Context) -> HistoryDragView {
        let view = HistoryDragView()
        view.record = record
        view.model = model
        view.panel = panel
        return view
    }

    func updateNSView(_ view: HistoryDragView, context: Context) {
        view.record = record
        view.model = model
        view.panel = panel
    }
}

private final class HistoryDragView: NSView, NSDraggingSource {
    var record: HistoryRecord?
    weak var model: HistoryPanelModel?
    weak var panel: HistoryPanel?
    private var down: CGPoint?
    private var dragged = false

    override func hitTest(_ point: NSPoint) -> NSView? {
        bounds.contains(convert(point, from: superview)) ? self : nil
    }

    /// What the drag in progress took. The selection can change before it ends.
    private var dragging: [UUID] = []

    override func mouseDown(with event: NSEvent) {
        down = event.locationInWindow
        dragged = false
        if let record { model?.press(record, flags: event.modifierFlags) }
    }

    override func mouseDragged(with event: NSEvent) {
        guard !dragged, let down, down.distance(to: event.locationInWindow) > 4, let model, let record else { return }
        dragged = true
        let urls = model.dragURLs(for: record)
        dragging = model.targets(for: record).map(\.id)
        HistoryDragClones.begin(dragging)
        let items = urls.map { url -> NSDraggingItem in
            let item = NSDraggingItem(pasteboardWriter: url as NSURL)
            item.setDraggingFrame(bounds, contents: NSImage(contentsOf: url))
            return item
        }
        guard !items.isEmpty else { return HistoryDragClones.end(dragging) }
        beginDraggingSession(with: items, event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        if let record {
            model?.release(record, dragged: dragged, flags: event.modifierFlags)
        }
        if !dragged, event.clickCount >= 2, let record {
            model?.edit(record)
            panel?.close()
        }
        down = nil
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        HistoryDragClones.end(dragging)
        dragging = []
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }
}
