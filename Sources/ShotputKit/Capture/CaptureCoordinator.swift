import AppKit
import ScreenCaptureKit

/// Runs a capture from trigger to delivery: still, selection, clipboard, then preview or editor.
@MainActor
final class CaptureCoordinator {
    typealias Mode = SelectionOverlay.Mode

    /// What happens to a selection once it's made.
    enum Purpose {
        /// The image, followed by whatever Settings says comes after a capture.
        case image
        /// The image, straight into the editor.
        case annotate
        /// The text in it, copied.
        case text
        /// The start of a scrolling capture.
        case scroll
        /// The image, taken again after a countdown.
        case timer

        /// Whether the selected pixels themselves are what the capture is for.
        var usesStill: Bool { self == .image || self == .annotate || self == .text }
    }

    static let shared = CaptureCoordinator()

    private(set) var lastCapture: Capture?
    /// The last area selected, in global Cocoa coordinates, for L("Repeat last area").
    private var lastArea: CGRect?
    private var overlay: SelectionOverlay?
    /// What the open selection is for. Another capture shortcut can change it.
    private var purpose = Purpose.image {
        didSet { overlay?.purpose = purpose }
    }
    /// Today's window list, for a window captured on its own: asked for as soon as a selection
    /// is picking windows, so the click doesn't wait for it.
    private var windowContent: Task<SCShareableContent, Error>?
    /// When the current capture began starting, while it is still on its way to the screen.
    private var startedAt: Date?
    /// When the last selection closed. A shortcut that fires twice, as some mouse utilities do
    /// on press and release, would otherwise open a second selection over the finished one.
    private var overlayClosedAt = Date.distantPast

    private var isStarting: Bool {
        // ScreenCaptureKit can stall; never let one stuck request swallow every shortcut after it.
        guard let startedAt else { return false }
        return Date().timeIntervalSince(startedAt) < 4
    }

    func capture(_ mode: Mode, for wanted: Purpose = .image) {
        // Before anything else: the second half of a doubled shortcut must not stop the scrolling
        // or timed capture the selection has just started.
        guard overlay != nil || Date().timeIntervalSince(overlayClosedAt) > 0.35 else { return }
        // One scrolling or timed capture at a time; starting another puts the first away.
        if ScrollCapture.shared.isActive {
            // The same shortcut again means the scrolling is done.
            if wanted == .scroll { return ScrollCapture.shared.finish() }
            ScrollCapture.shared.cancel()
        }
        if CaptureTimer.shared.isActive {
            CaptureTimer.shared.cancel()
            if wanted == .timer { return }
        }
        if let overlay {
            // The same shortcut again backs out, so one mouse button can toggle. A different one
            // switches the open selection to what it asks for.
            if mode == .screen {
                purpose = wanted
                overlay.finishWithScreen()
            } else if mode == overlay.mode, wanted == purpose {
                overlay.cancel()
            } else {
                purpose = wanted
                overlay.setMode(mode)
            }
            return
        }
        guard !isStarting, ScreenPermission.ensure() else { return }
        let token = Date()
        startedAt = token
        let previousApp = NSWorkspace.shared.frontmostApplication

        Task {
            defer { if startedAt == token { startedAt = nil } }
            do {
                if mode == .screen, !wanted.usesStill {
                    guard let screen = NSScreen.underMouse else { return }
                    begin(wanted, CaptureRegion(rect: screen.frame, screen: screen), appName: previousApp?.localizedName)
                    return
                }
                if mode == .screen {
                    guard let shot = try await ScreenCapturer.stills(
                        only: NSScreen.underMouse, showsCursor: Settings.shared.showsPointer
                    ).first, startedAt == token else { return }
                    let capture = Capture(image: shot.image, scale: shot.scale, screen: shot.screen)
                    capture.appName = previousApp?.localizedName
                    deliver(capture, annotate: wanted == .annotate)
                    return
                }

                let shots = try await ScreenCapturer.stills()
                guard !shots.isEmpty, startedAt == token, overlay == nil else { return }
                let overlay = SelectionOverlay(mode: mode)
                self.overlay = overlay
                purpose = wanted
                overlay.onModeChange = { [weak self] in self?.prepareWindowContent(for: $0) }
                overlay.present(shots: shots, windows: ScreenCapturer.onScreenWindows()) { outcome in
                    self.overlay = nil
                    self.overlayClosedAt = Date()
                    let content = self.windowContent
                    self.windowContent = nil
                    self.finish(outcome, content: content, purpose: self.purpose, previousApp: previousApp)
                }
                prepareWindowContent(for: mode)
            } catch {
                ScreenPermission.explain()
            }
        }
    }

    private func prepareWindowContent(for mode: Mode) {
        guard mode == .window, windowContent == nil else { return }
        windowContent = Task { try await ScreenCapturer.shareableContent() }
    }

    private func finish(
        _ outcome: SelectionOverlay.Outcome, content: Task<SCShareableContent, Error>?, purpose: Purpose,
        previousApp: NSRunningApplication?
    ) {
        let annotate = purpose == .annotate, readText = purpose == .text
        // Hand focus back, so a paste lands where the user was working. The editor keeps it instead.
        var opensEditor = purpose.usesStill && !readText && (annotate || Settings.shared.afterCapture == .editor)
        if case .color = outcome { opensEditor = false }
        if case .cancelled = outcome {
            content?.cancel()
            previousApp?.activate()
            return
        }
        if !opensEditor { previousApp?.activate() }
        let appName = previousApp?.localizedName

        if !purpose.usesStill, let region = CaptureRegion(outcome) {
            content?.cancel()
            begin(purpose, region, appName: appName)
            return
        }

        switch outcome {
        case .cancelled:
            break
        case let .color(ink):
            content?.cancel()
            Output.copyToClipboard(text: ink.hexString)
            HUD.show(String(format: L("Copied %@"), ink.hexString), icon: .eyedropper)
        case let .screen(shot):
            content?.cancel()
            if readText {
                copyText(in: shot.image)
                return
            }
            let capture = Capture(image: shot.image, scale: shot.scale, screen: shot.screen)
            capture.appName = appName
            deliver(capture, annotate: annotate)
        case let .area(rect, shot):
            content?.cancel()
            guard let image = shot.crop(rect) else { return }
            let origin = shot.screen.frame.origin
            lastArea = rect.offsetBy(dx: origin.x, dy: origin.y)
            if readText {
                copyText(in: image)
                return
            }
            let capture = Capture(image: image, scale: shot.scale, screenRect: rect.offsetBy(dx: origin.x, dy: origin.y), screen: shot.screen)
            capture.appName = appName
            deliver(capture, annotate: annotate)
        case let .window(info, shot):
            Task {
                // Prefer the window on its own. Fall back to the still if it has gone away.
                let capture: Capture
                let settings = Settings.shared
                let fresh: SCShareableContent? = if let content { try? await content.value } else { try? await ScreenCapturer.shareableContent() }
                if let content = fresh,
                   let result = try? await ScreenCapturer.captureWindow(info.id, in: content, includesShadow: settings.windowShadow) {
                    if let style = settings.windowBackdrop {
                        let wallpaper = style.fill == .wallpaper ? await Backdrop.wallpaper(for: shot.screen) : nil
                        let framed = Backdrop.compose(
                            result.image, scale: result.scale, style: style, wallpaper: wallpaper, addsShadow: !settings.windowShadow
                        )
                        capture = Capture(image: framed, scale: result.scale, screenRect: info.frame, screen: shot.screen)
                        capture.backdrop = (result.image, style)
                    } else {
                        capture = Capture(image: result.image, scale: result.scale, screenRect: info.frame, screen: shot.screen)
                    }
                } else {
                    let origin = shot.screen.frame.origin
                    let local = info.frame.offsetBy(dx: -origin.x, dy: -origin.y).intersection(CGRect(origin: .zero, size: shot.screen.frame.size))
                    guard let image = shot.crop(local) else { return }
                    capture = Capture(image: image, scale: shot.scale, screenRect: info.frame, screen: shot.screen)
                }
                if readText {
                    copyText(in: capture.image)
                    return
                }
                capture.appName = info.ownerName ?? appName
                deliver(capture, annotate: annotate)
            }
        }
    }

    /// Hands a selection to whatever works on the live screen rather than the still.
    private func begin(_ purpose: Purpose, _ region: CaptureRegion, appName: String?) {
        switch purpose {
        case .image, .annotate, .text: break
        case .scroll: ScrollCapture.shared.begin(region, appName: appName)
        case .timer: CaptureTimer.shared.begin(region, appName: appName)
        }
    }

    private func copyText(in image: CGImage) {
        DispatchQueue.global(qos: .userInitiated).async {
            let code = CodeReader.payload(in: image)
            DispatchQueue.main.async {
                if let code {
                    Output.copyToClipboard(text: code)
                    HUD.show(L("Copied what the code says"), icon: .qrCode)
                    return
                }
                TextRecognizer.recognize(image) { text, lines in
                    guard let text else {
                        HUD.show(L("No text found"), icon: .textFound)
                        return
                    }
                    Output.copyToClipboard(text: text)
                    HUD.show(String(format: lines == 1 ? L("Copied %d line of text") : L("Copied %d lines of text"), lines))
                }
            }
        }
    }

    /// Everything that follows a finished capture: clipboard, saving, history, then the preview or
    /// editor. Scrolling and timed captures come through here too.
    func deliver(_ capture: Capture, annotate: Bool = false) {
        retire(lastCapture)
        lastCapture = capture
        let settings = Settings.shared
        let after = annotate ? Settings.AfterCapture.editor : settings.afterCapture

        let savesToFolder = settings.savesEveryCapture && settings.resolvedSaveFolder() != nil
        let copiesPath = settings.copiesPath
        if settings.playsSound { CaptureSound.play() }
        if settings.showsFlash, let rect = capture.screenRect { CaptureFlash.show(over: rect) }
        NotificationCenter.default.post(name: .shotputDidCapture, object: nil)
        CaptureHistory.shared.add(capture)

        // The clipboard as this capture left it, so its path is never added over something newer.
        // Only touched on the main thread.
        nonisolated(unsafe) var copied: Int?
        // The clipboard is filled straight away in every mode, so pasting never waits on a choice.
        DispatchQueue.global(qos: .userInitiated).async {
            guard let png = capture.png() else { return }
            DispatchQueue.main.async { [weak self] in
                // A large capture can finish encoding after a small one taken later, or after the
                // editor has copied it with its marks. The newest wins.
                guard self?.lastCapture === capture, !capture.isEdited else { return }
                Output.copyToClipboard(png.data)
                copied = NSPasteboard.general.changeCount
            }
            // After the clipboard, which shouldn't wait for a second encoding as JPEG or HEIC.
            guard savesToFolder, let file = capture.fileData() else { return }
            DispatchQueue.main.async {
                Output.save(file, relativeTo: nil) { [weak self] url in
                    // Only while the clipboard still holds this capture and nothing newer.
                    guard let url, copiesPath, self?.lastCapture === capture, !capture.isEdited,
                          NSPasteboard.general.changeCount == copied else { return }
                    Output.copyToClipboard(png.data, path: url)
                }
            }
        }

        switch after {
        case .preview: PreviewPanelController.shared.show(capture)
        case .editor: EditorManager.shared.open(capture)
        case .clipboard: break
        }
    }

    /// A screenshot macOS took and saved itself. It already made its sound and flash, and its
    /// file is the saved copy, so this only fills the clipboard and shows what comes next.
    func adoptMacScreenshot(_ capture: Capture) {
        retire(lastCapture)
        lastCapture = capture
        NotificationCenter.default.post(name: .shotputDidCapture, object: nil)
        CaptureHistory.shared.add(capture)
        DispatchQueue.global(qos: .userInitiated).async {
            guard let png = capture.png() else { return }
            DispatchQueue.main.async { [weak self] in
                if self?.lastCapture === capture, !capture.isEdited { Output.copyToClipboard(png.data) }
            }
        }
        switch Settings.shared.afterCapture {
        case .preview: PreviewPanelController.shared.show(capture)
        case .editor: EditorManager.shared.open(capture)
        case .clipboard: break
        }
    }

    /// The newest capture keeps its raw pixels, so annotating or floating it is instant. Once
    /// another arrives it trades them for its PNG; opening it again decodes it then.
    private func retire(_ capture: Capture?) {
        guard let capture else { return }
        DispatchQueue.global(qos: .utility).async {
            _ = capture.png()
            capture.compact()
        }
    }

    /// Captures the area chosen last time again, straight away. Starts a normal selection when
    /// there is no earlier area or its display has gone.
    func repeatLastArea() {
        guard overlay == nil, !isStarting else { return }
        guard let area = lastArea,
              let screen = NSScreen.screens.first(where: { $0.frame.intersects(area) }) else {
            capture(.area)
            return
        }
        guard ScreenPermission.ensure() else { return }
        let token = Date()
        startedAt = token
        let appName = NSWorkspace.shared.frontmostApplication?.localizedName
        Task {
            defer { if startedAt == token { startedAt = nil } }
            do {
                guard let shot = try await ScreenCapturer.stills(only: screen).first else { return }
                let local = area.offsetBy(dx: -screen.frame.minX, dy: -screen.frame.minY)
                    .intersection(CGRect(origin: .zero, size: screen.frame.size))
                guard !local.isEmpty, let image = shot.crop(local) else { return }
                let capture = Capture(image: image, scale: shot.scale, screenRect: area, screen: screen)
                capture.appName = appName
                deliver(capture, annotate: false)
            } catch {
                ScreenPermission.explain()
            }
        }
    }

    func annotateLast() {
        guard let lastCapture else {
            annotateClipboard()
            return
        }
        PreviewPanelController.shared.dismiss(lastCapture)
        // History may already have a live capture for this row, with later redactions.
        if let id = lastCapture.historyID, let live = CaptureHistory.shared.liveCapture(for: id) {
            EditorManager.shared.open(live)
        } else {
            EditorManager.shared.open(lastCapture)
        }
    }

    /// Opens whatever image is on the clipboard, so screenshots from other tools can be marked up too.
    func annotateClipboard() {
        guard let image = NSImage(pasteboard: .general)?.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            NSSound.beep()
            return
        }
        open(image: image)
    }

    func open(file url: URL) {
        guard let image = ImageCoding.load(url) else {
            NSSound.beep()
            return
        }
        open(image: image)
    }

    private func open(image: CGImage) {
        // Images from elsewhere carry no reliable density, so treat them as this screen's.
        let scale = NSScreen.underMouse?.backingScaleFactor ?? 2
        let capture = Capture(image: image, scale: scale)
        lastCapture = capture
        EditorManager.shared.open(capture)
    }
}

extension Notification.Name {
    static let shotputDidCapture = Notification.Name("ShotputDidCapture")
}

/// A brief shutter over what was just captured, so the eye knows it landed. It runs after the
/// overlay has gone, in its own window, so it never delays the clipboard.
@MainActor
enum CaptureFlash {
    static func show(over rect: CGRect) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, rect.width > 8, rect.height > 8 else { return }
        let panel = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .screenSaver
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let view = NSView(frame: CGRect(origin: .zero, size: rect.size))
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.white.cgColor
        view.layer?.cornerRadius = 4
        panel.contentView = view
        panel.alphaValue = 0.32
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.22
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 0
        }, completionHandler: { panel.orderOut(nil) })
    }
}

/// The system's own screenshot sound, so Shotput sounds like the Mac it runs on.
enum CaptureSound {
    private static let sound: NSSound? = {
        let system = "/System/Library/Components/CoreAudio.component/Contents/SharedSupport/SystemSounds/system/Screen Capture.aif"
        return NSSound(contentsOfFile: system, byReference: true) ?? NSSound(named: "Tink")
    }()

    static func play() {
        sound?.stop()
        sound?.play()
    }
}

enum ScreenPermission {
    /// True when captures can proceed. Otherwise starts the system prompt, or explains how to allow it.
    @MainActor
    static func ensure() -> Bool {
        if CGPreflightScreenCaptureAccess() { return true }
        let askedBefore = UserDefaults.standard.bool(forKey: "askedForScreenRecording")
        UserDefaults.standard.set(true, forKey: "askedForScreenRecording")
        // The first request shows the system's own prompt. After that it is silent, so explain.
        if !CGRequestScreenCaptureAccess(), askedBefore { explain() }
        return false
    }

    @MainActor
    static func explain() {
        let alert = NSAlert()
        alert.messageText = L("Shotput needs Screen Recording")
        alert.informativeText = L("macOS only lets Shotput see your screen while you take a screenshot, and only once you allow it. Turn Shotput on under Screen & System Audio Recording, then reopen it.")
        alert.addButton(withTitle: L("Open System Settings"))
        alert.addButton(withTitle: L("Not now"))
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            openSettings()
        }
    }

    static func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }
}
