import AppKit
import Carbon.HIToolbox
import ScreenCaptureKit

/// Owns the overlay, shortcuts and stream for one scrolling capture.
@MainActor
final class ScrollCapture {
    static let shared = ScrollCapture()
    var isActive: Bool { session != nil }

    private var session: Session?
    /// Where the finished image goes. Checks swap it, so they leave the clipboard alone.
    var deliver: (Capture) -> Void = { CaptureCoordinator.shared.deliver($0) }

    func begin(_ region: CaptureRegion, appName: String?) {
        guard let displayID = region.screen.displayID else {
            if !NSScreen.screens.isEmpty { HUD.show(L("The display changed during scrolling capture."), icon: .warning) }
            return
        }
        cancel()

        let session = Session(region: region, appName: appName)
        self.session = session
        session.ui = ScrollControls(region: region, done: { [weak self] in self?.finish() }, cancel: { [weak self] in self?.cancel() })
        let keys = HotKeyCenter(signature: 0x5343_524C)
        keys.register([
            (Shortcut(keyCode: kVK_Return, []), { [weak self, weak session] in
                Task { @MainActor in
                    if let session, self?.session === session { self?.finish() }
                }
            }),
            (Shortcut(keyCode: kVK_ANSI_KeypadEnter, []), { [weak self, weak session] in
                Task { @MainActor in
                    if let session, self?.session === session { self?.finish() }
                }
            }),
            (Shortcut(keyCode: kVK_Escape, []), { [weak self, weak session] in
                Task { @MainActor in
                    if let session, self?.session === session { self?.cancel() }
                }
            })
        ])
        session.keys = keys
        session.observer = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self, weak session] _ in
            MainActor.assumeIsolated {
                guard let session, self?.session === session else { return }
                // Moving a display also invalidates the global coordinates of the overlays.
                self?.end(session, deliver: true, message: L("The display changed during scrolling capture."))
            }
        }

        let token = session.id
        let receiver = ScrollStreamReceiver(
            progress: { [weak self] height, image, lost, limit in
                Task { @MainActor in
                    guard let self, let session = self.session, session.id == token, !session.ending else { return }
                    session.watchdog?.cancel()
                    session.watchdog = nil
                    session.ui?.update(height: height, preview: image, lost: lost)
                    if limit { self.end(session, deliver: true) }
                }
            },
            failed: { [weak self] in
                Task { @MainActor in
                    guard let session = self?.session, session.id == token else { return }
                    self?.end(session, deliver: true, message: L("Scrolling capture stopped."))
                }
            }
        )
        session.receiver = receiver
        session.watchdog = Task { [weak self, weak session] in
            do {
                try await Task.sleep(for: .seconds(5))
            } catch { return }
            guard let session, self?.session === session else { return }
            self?.end(session, deliver: true, message: L("Scrolling capture couldn’t start."))
        }
        session.start = Task { [weak self, weak session] in
            await self?.startStream(displayID: displayID, token: token, session: session)
        }
    }

    func finish() {
        guard let session else { return }
        end(session, deliver: true)
    }

    func cancel() {
        guard let session else { return }
        end(session, deliver: false)
    }

    private func startStream(displayID: CGDirectDisplayID, token: UUID, session: Session?) async {
        guard let region = session?.region, let receiver = session?.receiver else { return }
        do {
            var content = try await ScreenCapturer.shareableContent()
            // Order our panels before asking for the app's identity so the filter can exclude them.
            let pid = ProcessInfo.processInfo.processIdentifier
            if !content.applications.contains(where: { $0.processID == pid }) {
                content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            }
            guard let current = self.session, current.id == token, !current.ending else { return }
            guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
                end(current, deliver: true, message: L("The display changed during scrolling capture."))
                return
            }
            let ownApp = content.applications.filter { $0.processID == pid }
            guard !ownApp.isEmpty else {
                end(current, deliver: true, message: L("Scrolling capture couldn’t start."))
                return
            }
            let filter = SCContentFilter(display: display, excludingApplications: ownApp, exceptingWindows: [])
            let scale = CGFloat(filter.pointPixelScale)
            let source = region.displayRect.applying(CGAffineTransform(scaleX: scale, y: scale)).integral
                .intersection(CGRect(x: 0, y: 0, width: CGFloat(display.width) * scale, height: CGFloat(display.height) * scale))
            guard scale > 0, !source.isEmpty else {
                end(current, deliver: true, message: L("Scrolling capture couldn’t start."))
                return
            }
            let configuration = SCStreamConfiguration()
            configuration.sourceRect = source.applying(CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
            configuration.width = Int(source.width)
            configuration.height = Int(source.height)
            configuration.captureResolution = .best
            configuration.pixelFormat = kCVPixelFormatType_32BGRA
            configuration.colorSpaceName = CGColorSpace.sRGB
            configuration.minimumFrameInterval = CMTime(value: 1, timescale: 60)
            configuration.showsCursor = false
            configuration.queueDepth = 3
            current.scale = scale

            let stream = SCStream(filter: filter, configuration: configuration, delegate: receiver)
            try stream.addStreamOutput(receiver, type: .screen, sampleHandlerQueue: receiver.queue)
            do {
                try await stream.startCapture()
            } catch {
                try? stream.removeStreamOutput(receiver, type: .screen)
                throw error
            }
            guard self.session === current, !current.ending else {
                try? stream.removeStreamOutput(receiver, type: .screen)
                try? await stream.stopCapture()
                return
            }
            current.start = nil
            current.stream = stream
        } catch {
            guard let current = self.session, current.id == token, !current.ending else { return }
            end(current, deliver: true, message: L("Scrolling capture couldn’t start."))
        }
    }

    private func end(_ session: Session, deliver: Bool, message: String? = nil) {
        guard !session.ending else { return }
        session.ending = true
        session.keys?.unregisterAll()
        session.keys = nil
        session.start?.cancel()
        session.start = nil
        session.watchdog?.cancel()
        session.watchdog = nil
        if let observer = session.observer { NotificationCenter.default.removeObserver(observer) }
        session.observer = nil
        session.ui?.close()
        session.ui = nil

        let receiver = session.receiver
        session.receiver = nil
        if let stream = session.stream, let receiver {
            session.stream = nil
            try? stream.removeStreamOutput(receiver, type: .screen)
            Task { try? await stream.stopCapture() }
        }
        // Free for the next capture straight away. This one holds on to its session until its image
        // is put together, so starting another can't lose it.
        self.session = nil
        receiver?.close(deliver: deliver) { [weak self] image in
            Task { @MainActor in
                guard deliver, let self else { return }
                guard let image else {
                    if !NSScreen.screens.isEmpty {
                        HUD.show(message ?? L("There’s no scrolling image yet."), icon: .warning)
                    }
                    return
                }
                let screen = NSScreen.screens.first { $0.displayID == session.region.screen.displayID }
                let rect = screen?.frame == session.region.screen.frame ? session.region.rect : nil
                let capture = Capture(image: image, scale: session.scale, screenRect: rect, screen: screen)
                capture.appName = session.appName
                self.deliver(capture)
            }
        }
    }

    @MainActor
    private final class Session {
        let id = UUID()
        let region: CaptureRegion
        let appName: String?
        var scale: CGFloat = 1
        var ui: ScrollControls?
        var keys: HotKeyCenter?
        var observer: Any?
        var watchdog: Task<Void, Never>?
        var start: Task<Void, Never>?
        var stream: SCStream?
        var receiver: ScrollStreamReceiver?
        var ending = false

        init(region: CaptureRegion, appName: String?) {
            self.region = region
            self.appName = appName
        }
    }
}
