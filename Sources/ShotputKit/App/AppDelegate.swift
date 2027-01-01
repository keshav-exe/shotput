import AppKit
import Combine
import SwiftUI

/// Shotput lives in the menu bar. While an editor or the settings window is open it joins the
/// Dock and the app switcher, so those windows are easy to get back to.
final class AppPresence {
    static let shared = AppPresence()
    private var openWindows = 0

    func windowDidOpen() {
        openWindows += 1
        if openWindows == 1 { NSApp.setActivationPolicy(.regular) }
    }

    func windowDidClose() {
        openWindows = max(0, openWindows - 1)
        DispatchQueue.main.async { [self] in
            if openWindows == 0 { NSApp.setActivationPolicy(.accessory) }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {

    private var statusItem: NSStatusItem?
    private var settingsController: SettingsWindowController?
    private var onboarding: OnboardingWindowController?
    private var subscriptions = Set<AnyCancellable>()
    private var statusMenu: NSMenu?

    func applicationDidFinishLaunching(_ notification: Notification) {
        Output.purgeTemporaryFiles()
        NSApp.mainMenu = MainMenu.build()
        AppIcon.shared.start()

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = Icon.capture.plain(label: "Shotput")
        let menu = NSMenu()
        menu.delegate = self
        statusMenu = menu
        // Left click opens the pinned tray; right click, or Control-click, the menu.
        item.button?.target = self
        item.button?.action = #selector(statusItemClicked(_:))
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        item.button?.toolTip = L("Shotput: click for pins, right-click for captures and settings")
        statusItem = item
        Settings.shared.$showsMenuBarIcon
            .sink { [weak item] visible in item?.isVisible = visible }
            .store(in: &subscriptions)
        // Covers every path that changes shortcuts, including Reset, wherever it happens.
        Settings.shared.$shortcuts
            .dropFirst()
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { _ in HotKeyCenter.reload() }
            .store(in: &subscriptions)

        NotificationCenter.default.publisher(for: .shotputDidCapture)
            .merge(with: NotificationCenter.default.publisher(for: .shotputDidPin))
            .sink { [weak self] _ in self?.pulseMenuBarIcon() }
            .store(in: &subscriptions)
        MenuBarAnchor.frame = { [weak item] in
            guard let button = item?.button, let window = button.window, item?.isVisible == true else { return nil }
            return window.convertToScreen(button.convert(button.bounds, to: nil))
        }

        HotKeyCenter.reload()
        ScreenCapturer.warmUp()
        EvenIcon.prepare()
        NotchDrop.shared.start()
        FinderBridge.shared.start()
        CaptureHistory.shared.start()
        Updates.shared.start()
        // Also gives macOS its thumbnail back where an earlier Shotput left it off and shouldn't have.
        if !MacScreenshotWatcher.shared.start() { MacScreenshotWatcher.shared.syncThumbnail() }
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { _ in MacScreenshotWatcher.shared.syncThumbnail() }
            .store(in: &subscriptions)

        if Settings.shared.consumeFirstLaunch() {
            OnboardingProgress.reset()
            OnboardingProgress.isFirstRun = true
            showOnboarding(.welcome)
        } else if let step = OnboardingProgress.unfinishedStep {
            OnboardingProgress.isFirstRun = true
            // Reopened before the guide was finished, usually after macOS quit Shotput to apply
            // Screen Recording.
            showOnboarding(step)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        MacScreenshotWatcher.shared.restoreThumbnailOnQuit()
        // Copies made for dragging and pinning: screenshots shouldn't sit on disk after quitting.
        Output.purgeTemporaryFiles()
    }

    /// The menu bar icon blinks like a shutter on each capture. It is the only feedback when
    /// Settings says to copy quietly.
    private func pulseMenuBarIcon() {
        guard let button = statusItem?.button, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        button.alphaValue = 0.25
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.35
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            button.animator().alphaValue = 1
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { showSettings(nil) }
        return true
    }

    // MARK: Opening files and links

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if url.isFileURL {
                CaptureCoordinator.shared.open(file: url)
            } else if url.scheme == "shotput" {
                handle(command: url.host ?? "")
            }
        }
    }

    /// `shotput://` links let launchers and Logi Options+ Smart Actions start a capture. Only
    /// commands that put interactive UI on screen are exposed. A silent full-screen capture is
    /// not, because any app can open a link and could use that to read the screen.
    private func handle(command: String) {
        guard Settings.shared.allowsLinks || command == "settings" else { return }
        switch command {
        case "area": HotAction.area.perform()
        case "annotate": HotAction.areaAnnotate.perform()
        case "window": HotAction.window.perform()
        case "last": HotAction.annotateLast.perform()
        case "text": HotAction.text.perform()
        case "clipboard": HotAction.annotateClipboard.perform()
        case "scroll": HotAction.scroll.perform()
        case "timer": HotAction.timer.perform()
        case "history": HotAction.history.perform()
        case "bar": HotAction.toolbar.perform()
        case "settings": showSettings(nil)
        default: break
        }
    }

    // MARK: Menu bar

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let shortcuts = Settings.shared.shortcuts


        func add(_ action: HotAction, _ selector: Selector) {
            let item = menu.addItem(withTitle: action.title, action: selector, keyEquivalent: "")
            item.target = self
            item.image = action.icon.plain()
            if let shortcut = shortcuts[action], shortcut.isSet, shortcut.keyName.count == 1 {
                item.keyEquivalent = shortcut.keyName.lowercased()
                item.keyEquivalentModifierMask = shortcut.flags
            }
        }

        add(.area, #selector(captureArea))
        add(.areaAnnotate, #selector(captureAreaAndAnnotate))
        add(.window, #selector(captureWindow))
        add(.screen, #selector(captureScreen))
        add(.repeatArea, #selector(repeatArea))
        add(.timer, #selector(captureAfterTimer))
        add(.scroll, #selector(captureScrolling))
        add(.text, #selector(copyText))
        menu.addItem(.separator())
        add(.history, #selector(showHistory))
        add(.annotateLast, #selector(annotateLast))
        add(.annotateClipboard, #selector(annotateClipboard))
        let float = menu.addItem(withTitle: L("Float Last Capture"), action: #selector(floatLast), keyEquivalent: "")
        float.target = self
        float.image = Icon.float.plain()
        if !FloatingShots.shared.isEmpty {
            menu.addItem(withTitle: L("Close All Floating Screenshots"), action: #selector(closeFloats), keyEquivalent: "").target = self
        }
        if !PreviewPanelController.shared.isEmpty {
            menu.addItem(withTitle: L("Close All Previews"), action: #selector(closePreviews), keyEquivalent: "").target = self
        }
        if shortcuts[.toolbar]?.isSet == true { add(.toolbar, #selector(openCaptureBar)) }
        menu.addItem(.separator())
        let settings = menu.addItem(withTitle: L("Settings…"), action: #selector(showSettings(_:)), keyEquivalent: ",")
        settings.target = self
        settings.image = Icon.settings.plain()
        let updates = menu.addItem(withTitle: L("Check for Updates…"), action: #selector(Updates.checkNow), keyEquivalent: "")
        updates.target = Updates.shared
        menu.addItem(withTitle: L("Quit Shotput"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            PinTray.shared.close()
            showStatusMenu()
        } else if Settings.shared.pinTarget == .notch {
            // One tray, in the notch, wherever it's opened from.
            NotchDrop.shared.toggleTray()
        } else {
            PinTray.shared.toggle(from: sender)
        }
    }

    private func showStatusMenu() {
        guard let statusItem, let statusMenu else { return }
        // Attached only while it shows, so a left click stays free for the tray.
        statusItem.menu = statusMenu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(annotateLast) || item.action == #selector(floatLast) { return CaptureCoordinator.shared.lastCapture != nil }
        if item.action == #selector(annotateClipboard) { return NSPasteboard.general.canReadObject(forClasses: [NSImage.self]) }
        return true
    }

    @objc private func captureArea() { HotAction.area.perform() }
    @objc private func captureAreaAndAnnotate() { HotAction.areaAnnotate.perform() }
    @objc private func captureWindow() { HotAction.window.perform() }
    @objc private func captureScreen() { HotAction.screen.perform() }
    @objc private func captureAfterTimer() { HotAction.timer.perform() }
    @objc private func captureScrolling() { HotAction.scroll.perform() }
    @objc private func showHistory() { HotAction.history.perform() }
    @objc private func annotateLast() { HotAction.annotateLast.perform() }
    @objc private func repeatArea() { HotAction.repeatArea.perform() }
    @objc private func copyText() { HotAction.text.perform() }
    @objc private func annotateClipboard() { CaptureCoordinator.shared.annotateClipboard() }
    @objc private func openCaptureBar() { CaptureBar.shared.show() }
    @objc private func floatLast() {
        guard let capture = CaptureCoordinator.shared.lastCapture else { return }
        FloatingShots.shared.float(capture)
    }
    @objc private func closeFloats() { FloatingShots.shared.closeAll() }
    @objc private func closePreviews() { PreviewPanelController.shared.dismissAll() }

    // MARK: Settings and the welcome guide

    @objc func showSettings(_ sender: Any?) {
        showSettings(pane: nil)
    }

    func showSettings(pane: SettingsWindowController.Pane?) {
        let controller = settingsController ?? {
            let controller = SettingsWindowController()
            controller.window?.delegate = self
            settingsController = controller
            return controller
        }()
        if let pane { controller.select(pane) }
        if controller.window?.isVisible == false { AppPresence.shared.windowDidOpen() }
        controller.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func showOnboarding(_ step: OnboardingWindowController.Step) {
        let controller = onboarding ?? {
            let controller = OnboardingWindowController(start: step)
            controller.onClose = { [weak self] in
                DispatchQueue.main.async { self?.onboarding = nil }
            }
            onboarding = controller
            return controller
        }()
        controller.show(step)
    }

    func windowWillClose(_ notification: Notification) {
        guard notification.object as? NSWindow === settingsController?.window else { return }
        AppPresence.shared.windowDidClose()
        // Settings holds every pane's views; let them go once it's closed, and build them
        // afresh next time. Afterwards, so the window finishes closing first.
        DispatchQueue.main.async { [weak self] in
            if self?.settingsController?.window?.isVisible == false { self?.settingsController = nil }
        }
    }
}

@MainActor
enum MainMenu {
    /// Shown while a Shotput window is open. Items with no target travel the responder chain, which
    /// is how ⌘C reaches the editor and text fields alike.
    static func build() -> NSMenu {
        let main = NSMenu()

        func submenu(_ title: String, _ build: (NSMenu) -> Void) {
            let item = NSMenuItem()
            let menu = NSMenu(title: title)
            build(menu)
            item.submenu = menu
            main.addItem(item)
        }

        func item(_ menu: NSMenu, _ title: String, _ action: Selector, _ key: String, _ flags: NSEvent.ModifierFlags = .command) {
            menu.addItem(withTitle: title, action: action, keyEquivalent: key).keyEquivalentModifierMask = flags
        }

        submenu("Shotput") { menu in
            item(menu, L("About Shotput"), #selector(NSApplication.orderFrontStandardAboutPanel(_:)), "")
            menu.addItem(.separator())
            item(menu, L("Settings…"), #selector(AppDelegate.showSettings(_:)), ",")
            menu.addItem(withTitle: L("Check for Updates…"), action: #selector(Updates.checkNow), keyEquivalent: "").target = Updates.shared
            menu.addItem(.separator())
            item(menu, L("Hide Shotput"), #selector(NSApplication.hide(_:)), "h")
            item(menu, L("Quit Shotput"), #selector(NSApplication.terminate(_:)), "q")
        }
        submenu(L("File")) { menu in
            item(menu, L("Save…"), #selector(EditorWindowController.saveDocument(_:)), "s")
            item(menu, L("Add Image…"), #selector(EditorWindowController.addImage(_:)), "")
            item(menu, L("Close"), #selector(NSWindow.performClose(_:)), "w")
        }
        submenu(L("Edit")) { menu in
            item(menu, L("Undo"), #selector(CanvasView.undo(_:)), "z")
            item(menu, L("Redo"), #selector(CanvasView.redo(_:)), "z", [.command, .shift])
            menu.addItem(.separator())
            item(menu, L("Cut"), #selector(NSText.cut(_:)), "x")
            item(menu, L("Copy"), #selector(NSText.copy(_:)), "c")
            item(menu, L("Paste"), #selector(NSText.paste(_:)), "v")
            item(menu, L("Cover Secrets"), #selector(EditorWindowController.coverSecrets(_:)), "b", [.command, .shift])
            item(menu, L("Delete"), #selector(NSText.delete(_:)), "")
            item(menu, L("Duplicate"), #selector(CanvasView.duplicate(_:)), "d")
            item(menu, L("Select All"), #selector(NSText.selectAll(_:)), "a")
        }
        submenu(L("Arrange")) { menu in
            item(menu, L("Bring Forward"), #selector(CanvasView.bringForward(_:)), "]")
            item(menu, L("Send Backward"), #selector(CanvasView.sendBackward(_:)), "[")
            item(menu, L("Bring to Front"), #selector(CanvasView.bringToFront(_:)), "]", [.command, .option])
            item(menu, L("Send to Back"), #selector(CanvasView.sendToBack(_:)), "[", [.command, .option])
            menu.addItem(.separator())
            // One mark lines up with the image; several line up with each other.
            for (tag, title) in [L("Align Left"), L("Align Centres"), L("Align Right"), L("Align Top"), L("Align Middles"), L("Align Bottom")].enumerated() {
                menu.addItem(withTitle: title, action: #selector(CanvasView.alignMarks(_:)), keyEquivalent: "").tag = tag
            }
            menu.addItem(.separator())
            item(menu, L("Distribute Horizontally"), #selector(CanvasView.distributeHorizontally(_:)), "")
            item(menu, L("Distribute Vertically"), #selector(CanvasView.distributeVertically(_:)), "")
        }
        submenu(L("View")) { menu in
            item(menu, L("Zoom In"), #selector(EditorWindowController.zoomImageIn(_:)), "+")
            item(menu, L("Zoom Out"), #selector(EditorWindowController.zoomImageOut(_:)), "-")
            item(menu, L("Actual Size"), #selector(EditorWindowController.zoomImageToActualSize(_:)), "0")
            item(menu, L("Zoom to Fit"), #selector(EditorWindowController.zoomImageToFit(_:)), "9")
        }
        submenu(L("Window")) { menu in
            item(menu, L("Minimize"), #selector(NSWindow.performMiniaturize(_:)), "m")
            NSApp.windowsMenu = menu
        }
        return main
    }
}
