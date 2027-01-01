import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

private extension NSToolbarItem.Identifier {
    static let crop = NSToolbarItem.Identifier("crop")
    static let style = NSToolbarItem.Identifier("style")
    static let pin = NSToolbarItem.Identifier("pin")
    static let cropControls = NSToolbarItem.Identifier("cropControls")
    static let cancelCrop = NSToolbarItem.Identifier("cancelCrop")
    static let applyCrop = NSToolbarItem.Identifier("applyCrop")
    static let recognizeText = NSToolbarItem.Identifier("recognizeText")
    /// Crop and Background, as one native group: Background stays selected while its sidebar is open.
    static let canvasTools = NSToolbarItem.Identifier("canvasTools")
    static let save = NSToolbarItem.Identifier("save")
    static let float = NSToolbarItem.Identifier("float")
    static let copy = NSToolbarItem.Identifier("copy")
    static let done = NSToolbarItem.Identifier("done")

    /// The tools, as one native select-one group: the system draws the selected tool inside the
    /// group's glass, the way segmented controls show their selection.
    static let tools = NSToolbarItem.Identifier("tools")
}

final class EditorWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate {
    /// Space kept clear under the image for the floating style bar.
    private static let bottomReserve: CGFloat = 68
    private static let margin: CGFloat = 40
    private static let minimumContent = CGSize(width: 1040, height: 460)

    let capture: Capture
    var onClose: ((EditorWindowController) -> Void)?

    let model: EditorModel
    let canvas: CanvasView
    private let scrollView = NSScrollView()
    /// The markup toolbar, and the one that replaces it while cropping.
    private var markupToolbar: NSToolbar!
    private lazy var cropToolbar: NSToolbar = {
        let toolbar = NSToolbar(identifier: "editor.crop")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        return toolbar
    }()
    private var actionItems: [NSToolbarItem.Identifier: (item: NSToolbarItem, icon: Icon)] = [:]
    private lazy var backdropControls: BackdropControls = {
        let controls = BackdropControls(current: model.backdrop?.style)
        controls.onChange = { [weak self] style, continuing in self?.applyBackdrop(style, continuing: continuing) }
        return controls
    }()
    private var wallpaper: CGImage?
    private var fitsWindow = true
    private var subscriptions = Set<AnyCancellable>()

    init(capture: Capture) {
        self.capture = capture
        model = EditorModel(base: capture.image, scale: capture.scale)
        if let framed = capture.backdrop { model.adoptBackdrop(plain: framed.plain, style: framed.style) }
        canvas = CanvasView(model: model)

        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: Self.minimumContent),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        super.init(window: window)

        window.title = "Shotput"
        window.titleVisibility = .hidden
        window.backgroundColor = Palette.background
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.delegate = self
        window.contentMinSize = Self.minimumContent

        let toolbar = NSToolbar(identifier: "editor.markup.v2")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = true
        toolbar.autosavesConfiguration = true
        markupToolbar = toolbar
        window.toolbar = toolbar
        window.toolbarStyle = .unified

        buildContent(in: window)
        canvas.onDone = { [weak self] in self?.done(nil) }
        canvas.onEscape = { [weak self] in
            guard let self else { return }
            Settings.shared.escapeInEditor == .copy ? self.done(nil) : self.close()
        }

        model.$tool
            .sink { [weak self] tool in self?.highlightTool(tool) }
            .store(in: &subscriptions)
        model.$crop
            .map { $0 != nil }
            .removeDuplicates()
            .sink { [weak self] cropping in self?.showCropToolbar(cropping) }
            .store(in: &subscriptions)
        NotificationCenter.default.addObserver(
            self, selector: #selector(userMagnified), name: NSScrollView.didEndLiveMagnifyNotification, object: scrollView
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func buildContent(in window: NSWindow) {
        let content = NSView()
        window.contentView = content

        let clip = CenteringClipView()
        clip.bottomReserve = Self.bottomReserve
        clip.drawsBackground = false
        scrollView.contentView = clip
        clip.registerForDraggedTypes([.fileURL, .png, .tiff])
        scrollView.documentView = canvas
        canvas.trackPointer(in: clip)
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.allowsMagnification = true
        scrollView.minMagnification = 0.1
        scrollView.maxMagnification = 16
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(scrollView)

        let bar = NSHostingView(rootView: EditorBar(model: model, actions: EditorBar.Actions(
            copyText: { [weak self] in self?.copyRecognizedText(nil) },
            float: { [weak self] in self?.floatOnScreen(nil) },
            pin: { [weak self] in self?.pinToMenuBar(nil) },
            save: { [weak self] in self?.saveDocument(nil) },
            autoRedact: { [weak self] in self?.coverSecrets(nil) },
            addImage: { [weak self] in self?.addImage(nil) }
        )))
        bar.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(bar)

        let canvasLeading = scrollView.leadingAnchor.constraint(equalTo: content.leadingAnchor)
        self.canvasLeading = canvasLeading
        NSLayoutConstraint.activate([
            canvasLeading,
            scrollView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: content.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            bar.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            bar.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -Metrics.spacingS),
        ])
    }

    // MARK: Presentation

    /// Shows the editor. When the capture's on-screen position is known and there is room, the
    /// image opens exactly where it was captured, so the screenshot appears to lift into the editor.
    func present() {
        guard let window else { return }
        layOut()
        // Left open last time: it opens with the editor.
        if isSidebarOpen {
            isSidebarOpen = false
            setSidebar(true, animated: false)
        }
        AppPresence.shared.windowDidOpen()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window.makeFirstResponder(canvas)
    }

    /// Sizes and places the window, then fits the image. Separate from `present` so the layout
    /// can be exercised without putting a window on screen.
    func layOut() {
        guard let window else { return }
        let screen = capture.screen ?? NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let chrome = window.frameRect(forContentRect: .zero).size
        let limit = CGSize(width: visible.width * 0.94 - chrome.width, height: visible.height * 0.94 - chrome.height)
        let image = model.size

        let content = CGSize(
            width: min(max(image.width + Self.margin * 2, Self.minimumContent.width), limit.width),
            height: min(max(image.height + Self.margin * 2 + Self.bottomReserve, Self.minimumContent.height), limit.height)
        )
        // Centre of the image area, measured from the bottom-left of the content rect.
        let imageCenter = CGPoint(x: content.width / 2, y: Self.bottomReserve + (content.height - Self.bottomReserve) / 2)
        let target = capture.screenRect?.center ?? CGPoint(x: visible.midX, y: visible.midY + Self.bottomReserve / 2)

        var frame = window.frameRect(forContentRect: CGRect(
            x: (target.x - imageCenter.x).rounded(), y: (target.y - imageCenter.y).rounded(),
            width: content.width, height: content.height
        ))
        frame.origin.x = min(max(frame.minX, visible.minX), visible.maxX - frame.width)
        frame.origin.y = min(max(frame.minY, visible.minY), visible.maxY - frame.height)
        window.setFrame(frame, display: false)
        window.layoutIfNeeded()
        zoomToFit()
    }

    private func zoomToFit() {
        let available = CGSize(
            width: scrollView.bounds.width - Self.margin * 2,
            height: scrollView.bounds.height - Self.margin * 2 - Self.bottomReserve
        )
        // Marks drawn past the image's edge are part of what's being fitted.
        let image = canvas.contentRect.size
        guard image.width > 0, image.height > 0, available.width > 0, available.height > 0 else { return }
        scrollView.magnification = min(1, available.width / image.width, available.height / image.height)
        fitsWindow = true
    }

    @objc private func userMagnified() { fitsWindow = false }

    func windowDidResize(_ notification: Notification) {
        if fitsWindow { zoomToFit() }
    }

    func windowWillClose(_ notification: Notification) {
        AppPresence.shared.windowDidClose()
        onClose?(self)
    }

    // MARK: Toolbar

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        if toolbar === cropToolbar { return [.crop, .cropControls, .flexibleSpace, .cancelCrop, .applyCrop] }
        // Copy text, Float, Pin, and Save sit in the bar under the image, as in most markup apps, so
        // the tools and their options fit on one row. Customize Toolbar can bring them up here.
        return [.canvasTools, .space, .tools, .style, .flexibleSpace, .copy, .done]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar) + [.recognizeText, .float, .pin, .save, .flexibleSpace, .space]
    }

    func toolbar(
        _ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        switch identifier {
        case .tools:
            let group = NSToolbarItemGroup(
                itemIdentifier: identifier,
                images: Tool.toolbar.map { $0.icon.plain(label: $0.title) },
                selectionMode: .selectOne,
                labels: Tool.toolbar.map(\.title),
                target: self, action: #selector(toolPicked(_:))
            )
            for (tool, item) in zip(Tool.toolbar, group.subitems) {
                item.toolTip = "\(tool.title)  \(String(tool.key).uppercased())"
            }
            group.label = L("Tools")
            group.paletteLabel = L("Tools")
            group.selectedIndex = Tool.toolbar.firstIndex(of: model.tool) ?? 0
            return group
        case .crop:
            let item = button(identifier, L("Crop"), .crop, #selector(toggleCrop(_:)), tip: L("Crop  C"))
            return item
        case .style:
            return hosted(identifier, L("Style"), StyleControls(model: model))
        case .cropControls:
            return hosted(identifier, L("Crop"), CropControls(model: model))
        case .cancelCrop:
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.title = L("Cancel")
            item.label = L("Cancel")
            item.toolTip = L("Leave the image as it was  Esc")
            item.target = self
            item.action = #selector(cancelCrop(_:))
            return item
        case .applyCrop:
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.title = L("Crop")
            item.label = L("Crop")
            item.toolTip = L("Crop  Return")
            item.style = .prominent
            item.target = self
            item.action = #selector(applyCrop(_:))
            return item
        case .canvasTools:
            let group = NSToolbarItemGroup(
                itemIdentifier: identifier,
                images: [Icon.crop.plain(label: L("Crop")), Icon.background.plain(label: L("Background"))],
                selectionMode: .selectAny,
                labels: [L("Crop"), L("Background")],
                target: self, action: #selector(canvasToolPicked(_:))
            )
            group.subitems[0].toolTip = L("Crop  C")
            group.subitems[1].toolTip = L("Background")
            group.label = L("Crop and Background")
            group.paletteLabel = L("Crop and Background")
            group.setSelected(isSidebarOpen, at: 1)
            canvasGroup = group
            return group
        case .recognizeText:
            return button(identifier, L("Copy text"), .readText, #selector(copyRecognizedText(_:)),
                          tip: L("Copy text: reads the text in this screenshot and copies it"))
        case .float:
            return button(identifier, L("Float"), .float, #selector(floatOnScreen(_:)),
                          tip: L("Float on screen: keeps this screenshot above every window"))
        case .pin:
            return button(identifier, L("Pin"), .pin, #selector(pinToMenuBar(_:)), tip: L("Pin to the menu bar"))
        case .save:
            return button(identifier, L("Save"), .save, #selector(saveDocument(_:)), tip: L("Save  ⌘S"))
        case .copy:
            return button(identifier, L("Copy"), .copy, #selector(copy(_:)),
                          tip: Settings.shared.editorClosesOnCopy ? L("Copy and close  ⌘C") : L("Copy image  ⌘C"))
        case .done:
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.title = L("Done")
            item.label = L("Done")
            item.toolTip = L("Copy and close  Return")
            item.style = .prominent
            item.target = self
            item.action = #selector(done(_:))
            return item
        default:
            return nil
        }
    }

    /// A toolbar item that holds SwiftUI controls and grows or shrinks with them.
    private func hosted(_ identifier: NSToolbarItem.Identifier, _ label: String, _ view: some View) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: identifier)
        let host = NSHostingView(rootView: view)
        host.sizingOptions = [.intrinsicContentSize]
        item.view = host
        item.label = label
        item.paletteLabel = label
        item.isBordered = false
        return item
    }

    private func showCropToolbar(_ cropping: Bool) {
        guard let window else { return }
        canvas.commitText()
        // Cropping takes the whole window; the sidebar steps aside for it.
        if cropping, isSidebarOpen { setSidebar(false) }
        window.toolbar = cropping ? cropToolbar : markupToolbar
        window.makeFirstResponder(canvas)
        canvas.updatePointer()
    }

    /// A standard bordered toolbar button, so hover and press come from the system.
    private func button(
        _ identifier: NSToolbarItem.Identifier, _ label: String, _ icon: Icon, _ action: Selector, tip: String
    ) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.image = icon.plain(label: label)
        item.label = label
        item.toolTip = tip
        item.isBordered = true
        item.target = self
        item.action = action
        actionItems[identifier] = (item, icon)
        return item
    }

    /// Shows a check in place of the button's icon for a moment, so the action visibly landed.
    private func confirm(_ identifier: NSToolbarItem.Identifier) {
        guard let (item, icon) = actionItems[identifier] else { return }
        item.image = Icon.checkmark.plain(label: item.label)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { item.image = icon.plain(label: item.label) }
    }

    @objc private func toolPicked(_ sender: NSToolbarItemGroup) {
        guard Tool.toolbar.indices.contains(sender.selectedIndex) else { return }
        let tool = Tool.toolbar[sender.selectedIndex]
        canvas.commitText()
        model.setTool(tool)
        window?.makeFirstResponder(canvas)
    }

    /// Keeps the group's selection on the current tool, however it was picked (keys, Select after a draw).
    private func highlightTool(_ tool: Tool) {
        guard let group = markupToolbar?.items.first(where: { $0.itemIdentifier == .tools }) as? NSToolbarItemGroup,
              let index = Tool.toolbar.firstIndex(of: tool), group.selectedIndex != index else { return }
        group.selectedIndex = index
    }

    // MARK: Crop

    @objc func toggleCrop(_ sender: Any?) {
        canvas.commitText()
        if model.crop == nil { model.beginCrop() } else { model.cancelCrop() }
    }

    @objc func cancelCrop(_ sender: Any?) { model.cancelCrop() }

    @objc func applyCrop(_ sender: Any?) {
        model.applyCrop()
        if fitsWindow { zoomToFit() }
    }

    // MARK: Actions

    /// Flattens into the capture, so the preview, drag and drop, and "annotate last" all see the result.
    private func commitToCapture(closing: Bool = false) -> CGImage? {
        canvas.commitText()
        // Out of sight at once, but only closed once the marks are safely in the capture.
        if closing { window?.orderOut(nil) }
        guard let image = AnnotationRenderer().flatten(
            base: model.base, scale: model.scale, annotations: model.annotations, outputScale: model.scale
        ) else {
            if closing {
                window?.makeKeyAndOrderFront(nil)
                NSSound.beep()
            }
            return nil
        }
        capture.replaceImage(image)
        CaptureHistory.shared.noteEdit(capture)
        // The marks are now part of the pixels, so the unframed original no longer matches.
        capture.backdrop = nil
        if closing { close() }
        return image
    }

    @objc func copy(_ sender: Any?) {
        copyImage(to: .general, done: false)
    }

    @objc func done(_ sender: Any?) {
        copyImage(to: .general, done: true)
    }

    func copyImage(to board: NSPasteboard, done: Bool) {
        let change = board.changeCount
        guard let image = commitToCapture(closing: done), board.changeCount == change else { return }
        EditorCopy().write(image, scale: capture.scale, to: board)
        guard !done else { return }
        // Selected marks ride along, so ⌘V in this editor or another pastes them as marks.
        canvas.addSelectedMarks(to: board)
        if Settings.shared.editorClosesOnCopy {
            close()
        } else {
            confirm(.copy)
            model.showToast(L("Copied"))
        }
    }

    /// Keeps the annotated screenshot on screen, above everything, in place of the editor.
    @objc func floatOnScreen(_ sender: Any?) {
        guard commitToCapture() != nil else { return }
        close()
        FloatingShots.shared.float(capture)
    }

    /// Pins the annotated screenshot to the menu bar. Pinning again replaces the earlier copy,
    /// so the pin always shows the latest marks.
    @objc func pinToMenuBar(_ sender: Any?) {
        guard commitToCapture() != nil else { return }
        let store = PinStore.shared
        if let earlier = store.pins.first(where: { $0.id == capture.id }) { store.remove(earlier, notify: false) }
        guard store.pin(capture) else { return }
        confirm(.pin)
        model.showToast(L("Pinned"))
    }

    @objc func saveDocument(_ sender: Any?) {
        guard commitToCapture() != nil, let file = capture.fileData() else { return }
        Output.save(file, relativeTo: window) { [weak self] url in
            guard let url else { return }
            self?.confirm(.save)
            self?.model.showToast("Saved to \(url.deletingLastPathComponent().lastPathComponent)")
        }
    }

    @objc func zoomImageIn(_ sender: Any?) { setMagnification(scrollView.magnification * 1.5) }
    @objc func zoomImageOut(_ sender: Any?) { setMagnification(scrollView.magnification / 1.5) }
    @objc func zoomImageToActualSize(_ sender: Any?) { setMagnification(1) }
    @objc func zoomImageToFit(_ sender: Any?) { zoomToFit() }

    private func setMagnification(_ value: CGFloat) {
        let visible = scrollView.documentVisibleRect
        scrollView.setMagnification(
            min(max(value, scrollView.minMagnification), scrollView.maxMagnification),
            centeredAt: CGPoint(x: visible.midX, y: visible.midY)
        )
        fitsWindow = false
    }

    // MARK: Background

    /// Crop was clicked, or Background toggled.
    @objc private func canvasToolPicked(_ sender: NSToolbarItemGroup) {
        if sender.isSelected(at: 0) {
            // Crop is a mode, not a state the button keeps.
            sender.setSelected(false, at: 0)
            toggleCrop(nil)
            return
        }
        setSidebar(sender.isSelected(at: 1))
    }

    @objc func showBackground(_ sender: Any?) { setSidebar(!isSidebarOpen) }

    private var isSidebarOpen = UserDefaults.standard.bool(forKey: "editor.backdrop.sidebar")
    private weak var canvasGroup: NSToolbarItemGroup?
    private var sidebarHost: NSView?
    private var sidebarLeading: NSLayoutConstraint?
    private var canvasLeading: NSLayoutConstraint?
    /// How much opening the sidebar widened the window, so closing it can give that back.
    private var widenedBy: CGFloat = 0
    private static let sidebarGap: CGFloat = 10

    private var sidebarSpace: CGFloat { BackdropSidebar.width + Self.sidebarGap * 2 }

    /// Opens or closes the Background sidebar. Opening widens the window when the screen has room,
    /// so the screenshot keeps its size; the canvas recentres in what's left.
    private func setSidebar(_ open: Bool, animated: Bool = true) {
        guard let window else { return }
        canvasGroup?.setSelected(open, at: 1)
        let host = sidebarHost ?? makeSidebar(in: window)
        if open {
            backdropControls.sync(model.backdrop?.style)
            backdropControls.hasOwnCorners = !Backdrop.hasOpaqueCorner(model.backdrop?.plain ?? model.base)
            loadDesktopThumbnail()
        }
        guard open != isSidebarOpen || !animated else { return }
        isSidebarOpen = open
        UserDefaults.standard.set(open, forKey: "editor.backdrop.sidebar")

        var frame = window.frame
        if open, let visible = window.screen?.visibleFrame, !window.styleMask.contains(.fullScreen) {
            let grow = min(sidebarSpace, max(0, visible.width - frame.width))
            frame.size.width += grow
            frame.origin.x = min(max(frame.minX - grow, visible.minX), visible.maxX - frame.width)
            widenedBy = grow
        } else if !open, widenedBy > 0 {
            frame.size.width -= widenedBy
            frame.origin.x += widenedBy
            widenedBy = 0
        }

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = animated && !reduceMotion ? 0.32 : 0
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1)
            context.allowsImplicitAnimation = true
            if frame != window.frame { window.animator().setFrame(frame, display: true) }
            sidebarLeading?.animator().constant = open ? Self.sidebarGap : -BackdropSidebar.width
            canvasLeading?.animator().constant = open ? sidebarSpace - Self.sidebarGap : 0
            host.animator().alphaValue = open ? 1 : 0
            window.contentView?.layoutSubtreeIfNeeded()
        }, completionHandler: { [weak self] in
            guard let self else { return }
            if self.fitsWindow { self.zoomToFit() }
        })
    }

    private func makeSidebar(in window: NSWindow) -> NSView {
        let sidebar = BackdropSidebar(controls: backdropControls) { [weak self] in self?.addPictures() }
            .clipShape(.rect(cornerRadius: 22, style: .continuous))
            .glassEffect(.regular, in: .rect(cornerRadius: 22, style: .continuous))
        let host = NSHostingView(rootView: sidebar)
        host.translatesAutoresizingMaskIntoConstraints = false
        host.alphaValue = 0
        guard let content = window.contentView else { return host }
        content.addSubview(host)
        let leading = host.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: -BackdropSidebar.width)
        NSLayoutConstraint.activate([
            leading,
            host.topAnchor.constraint(equalTo: content.topAnchor, constant: Self.sidebarGap),
            host.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -Self.sidebarGap),
            host.widthAnchor.constraint(equalToConstant: BackdropSidebar.width),
        ])
        sidebarLeading = leading
        sidebarHost = host
        return host
    }

    private func addPictures() {
        BackdropLibrary.shared.add(over: window) { [weak self] picture in
            self?.backdropControls.choose(.picture(picture.url))
        }
    }

    /// The desktop swatch shows the wallpaper behind this screenshot's screen, captured once.
    private func loadDesktopThumbnail() {
        guard backdropControls.desktopThumbnail == nil else { return }
        Task { @MainActor in
            if wallpaper == nil { wallpaper = await Backdrop.wallpaper(for: capture.screen) }
            guard let wallpaper else { return }
            let thumbnail = Self.thumbnail(of: wallpaper, longest: 120)
            backdropControls.desktopThumbnail = thumbnail
        }
    }

    private static func thumbnail(of image: CGImage, longest: CGFloat) -> NSImage? {
        let ratio = longest / CGFloat(max(image.width, image.height))
        let size = CGSize(width: (CGFloat(image.width) * ratio).rounded(), height: (CGFloat(image.height) * ratio).rounded())
        guard let ctx = CGContext(data: nil, width: Int(size.width) * 2, height: Int(size.height) * 2, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: size.width * 2, height: size.height * 2))
        return ctx.makeImage().map { NSImage(cgImage: $0, size: size) }
    }

    /// The picture behind a picture fill, loaded once and kept while the editor is open.
    private var loadedPicture: (url: URL, image: CGImage)?

    private func picture(for fill: Backdrop.Fill?) async -> CGImage? {
        switch fill {
        case .wallpaper:
            if wallpaper == nil { wallpaper = await Backdrop.wallpaper(for: capture.screen) }
            return wallpaper
        case let .picture(url):
            if let loadedPicture, loadedPicture.url == url { return loadedPicture.image }
            // Big enough for the framed screenshot at its full size, and no bigger.
            let plain = model.backdrop?.plain ?? model.base
            let longest = max(plain.width, plain.height) + Int(400 * model.scale)
            let image = await Task.detached(priority: .userInitiated) { () -> CGImage? in
                let accessing = url.startAccessingSecurityScopedResource()
                defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                return Backdrop.loadPicture(url, maxPixels: longest)
            }.value
            if let image { loadedPicture = (url, image) }
            return image
        default:
            return nil
        }
    }

    private func applyBackdrop(_ style: Backdrop.Style?, continuing: Bool) {
        canvas.commitText()
        let fill = style?.fill
        let ready: CGImage? = switch fill {
        case .wallpaper: wallpaper
        case let .picture(url): loadedPicture?.url == url ? loadedPicture?.image : nil
        default: nil
        }
        guard fill?.needsPicture == true, ready == nil else {
            model.setBackdrop(style, wallpaper: ready, coalesce: continuing)
            if fitsWindow { zoomToFit() }
            return
        }
        Task { @MainActor in
            let image = await picture(for: fill)
            // Only if that's still the choice once it has loaded.
            guard backdropControls.style?.fill == fill else { return }
            model.setBackdrop(backdropControls.style, wallpaper: image, coalesce: continuing)
            if fitsWindow { zoomToFit() }
        }
    }

    private var coveringSecrets = false

    /// Reads the screenshot and any pictures added to it off the main thread, then adds ordinary
    /// redact marks the person can move or undo.
    @objc func coverSecrets(_ sender: Any?) {
        guard !coveringSecrets, model.crop == nil else { return }
        coveringSecrets = true
        canvas.commitText()
        let base = model.base, scale = model.scale, geometry = model.geometry
        let pictures = model.annotations.filter { $0.tool == .image }
        let image = AnnotationRenderer().flatten(base: base, scale: scale, annotations: pictures, outputScale: scale) ?? base
        // Pictures past the edge move the canvas's corner, to a whole pixel.
        let canvas = Annotation.canvas(image: model.imageBounds, annotations: pictures)
        let corner = CGPoint(x: (canvas.minX * scale).rounded(.down) / scale, y: (canvas.minY * scale).rounded(.down) / scale)
        let size = CGSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
        let style = model.style(for: .redact)
        DispatchQueue.global(qos: .userInitiated).async {
            let hits = AutoRedact.find(in: image, size: size, geometry: geometry)
                .map { AutoRedact.Hit(rect: $0.rect.offsetBy(dx: corner.x, dy: corner.y), kind: $0.kind) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self] in
                    guard let self else { return }
                    self.coveringSecrets = false
                    // The screenshot changed while it was being read, so the boxes are in the wrong places.
                    guard self.model.base === base, self.model.annotations.filter({ $0.tool == .image }) == pictures else {
                        return self.coverSecrets(nil)
                    }
                    self.cover(hits, style: style)
                }
            }
        }
    }

    private func cover(_ hits: [AutoRedact.Hit], style: MarkStyle) {
        let marks = AutoRedact.marks(from: AutoRedact.uncovered(hits, existing: model.annotations), style: style)
        guard !marks.isEmpty else {
            return HUD.show(L("Nothing sensitive found. This is a helper, not a guarantee."), icon: .autoRedact)
        }
        model.addRedactions(marks)
        let message = marks.count == 1
            ? L("Covered 1 item. This is a helper, not a guarantee.")
            : String(format: L("Covered %d items. This is a helper, not a guarantee."), marks.count)
        HUD.show(message, icon: .autoRedact)
    }

    @objc func addImage(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.begin { [weak self] response in
            guard response == .OK, let self else { return }
            ImageInsert.load(panel.urls) { [weak self] in self?.canvas.insertImages($0, at: nil) }
        }
    }

    /// Reads the text in the screenshot on this Mac and copies it.
    @objc func copyRecognizedText(_ sender: Any?) {
        TextRecognizer.recognize(model.base) { [weak self] text, lines in
            guard let self else { return }
            if let text {
                Output.copyToClipboard(text: text)
                self.confirm(.recognizeText)
                self.model.showToast(String(format: lines == 1 ? L("Copied %d line of text") : L("Copied %d lines of text"), lines))
            } else {
                self.model.showToast(L("No text found"))
            }
        }
    }
}

/// Promise the PNG now, so even an immediate paste gets the new image. Usually the encoder
/// finishes first. Only an early paste or quit needs to wait for it.
private final class EditorCopy: NSObject, NSPasteboardTypeOwner {
    private let encoder = DispatchQueue(label: "Shotput.editor.png", qos: .userInitiated)
    private var png: Data?
    private var change = 0
    private var board: NSPasteboard?

    func write(_ image: CGImage, scale: CGFloat, to board: NSPasteboard) {
        self.board = board
        change = board.declareTypes([.png], owner: self)
        NotificationCenter.default.addObserver(self, selector: #selector(finish),
                                               name: NSApplication.willTerminateNotification, object: nil)
        // Encode these exact pixels even if a second Copy replaces the capture meanwhile.
        encoder.async { [self] in
            png = Output.encode(image, scale: scale)?.data
            DispatchQueue.main.async { self.finish() }
        }
    }

    func pasteboard(_ sender: NSPasteboard, provideDataForType type: NSPasteboard.PasteboardType) {
        finish()
    }

    @objc private func finish() {
        guard let board else { return }
        self.board = nil
        NotificationCenter.default.removeObserver(self)
        guard board.changeCount == change, let data = encoder.sync(execute: { png }),
              board.changeCount == change else { return }
        board.setData(data, forType: .png)
    }
}

/// Centres the image in the space above the style bar, and lets a zoomed image scroll clear of it.
private final class CenteringClipView: NSClipView {
    var bottomReserve: CGFloat = 0

    override func constrainBoundsRect(_ proposed: NSRect) -> NSRect {
        guard let document = documentView else { return super.constrainBoundsRect(proposed) }
        var rect = proposed
        let magnification = (superview as? NSScrollView)?.magnification ?? 1
        let size = document.frame.size
        // The image plus any marks past its edge: everything there is to scroll to.
        let content = (document as? CanvasView)?.contentRect ?? CGRect(origin: .zero, size: size)
        let availableHeight = rect.height - bottomReserve / magnification

        // When it all fits, the image sits in the middle, nudged only as far as it takes to keep
        // marks past its edge in view. When it doesn't, scroll anywhere across it.
        func origin(_ proposed: CGFloat, centred: CGFloat, low: CGFloat, high: CGFloat, visible: CGFloat) -> CGFloat {
            high - low <= visible
                ? min(max(centred, high - visible), low)
                : min(max(proposed, low), high - visible)
        }
        rect.origin.x = origin(rect.origin.x, centred: (size.width - rect.width) / 2,
                               low: content.minX, high: content.maxX, visible: rect.width)
        rect.origin.y = origin(rect.origin.y, centred: (size.height - availableHeight) / 2,
                               low: content.minY, high: content.maxY, visible: availableHeight)
        return rect
    }

    // The space around the image is canvas too: marks can be drawn there.
    private var canvas: CanvasView? { documentView as? CanvasView }
    override func mouseDown(with event: NSEvent) { canvas.map { $0.mouseDown(with: event) } ?? super.mouseDown(with: event) }
    override func mouseDragged(with event: NSEvent) { canvas.map { $0.mouseDragged(with: event) } ?? super.mouseDragged(with: event) }
    override func mouseUp(with event: NSEvent) { canvas.map { $0.mouseUp(with: event) } ?? super.mouseUp(with: event) }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { canvas?.draggingEntered(sender) ?? [] }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { canvas?.draggingUpdated(sender) ?? [] }
    override func draggingExited(_ sender: NSDraggingInfo?) { canvas?.draggingExited(sender) }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool { canvas?.performDragOperation(sender) ?? false }
}

/// Keeps editors alive while their windows are open.
final class EditorManager {
    static let shared = EditorManager()
    private var controllers: [EditorWindowController] = []

    func open(_ capture: Capture) {
        if let existing = controllers.first(where: {
            $0.capture === capture || (capture.historyID != nil && $0.capture.historyID == capture.historyID)
        }) {
            existing.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let controller = EditorWindowController(capture: capture)
        controller.onClose = { [weak self] closed in
            // Released on the next turn, once AppKit has finished closing the window.
            DispatchQueue.main.async { self?.controllers.removeAll { $0 === closed } }
        }
        controllers.append(controller)
        controller.present()
    }
}
