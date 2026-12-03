import AppKit

/// With Clove installed and running, Shotput lives inside Clove's island as a tab instead of
/// drawing an island of its own. Two islands over one notch can only take turns; one island with
/// a Shotput tab never has to.
///
/// Clove reads the pins straight from Shotput's container (both apps are signed by the same team,
/// so macOS lets it) and draws them. Everything that changes them still happens here: Clove asks,
/// by distributed notification, and Shotput does it. A sandboxed app may post and receive a
/// notification's name and its `object` string, nothing more, so every message fits in those two.
///
/// - Clove posts `host` with "on" or "off" when it takes the notch for Shotput or gives it back,
///   and again in answer to Shotput's `hello`.
/// - Clove posts `command` with what to do: "area", "window", "text", "open:<id>",
///   "remove:<id>", "removeAll", "import", "pinCapture:<id>", "settings".
/// - Shotput posts `state` with whether it takes notch drops, `pinsDidChange` when the pins
///   change, `didPin` with the newest pin's id when something's pinned, `dragCapture` with a
///   capture's id when a preview starts being dragged, and `showPins` when its menu bar icon is
///   clicked.
@MainActor
enum CloveHost {
    static let cloveBundleID = "com.kshvbgde.clove"

    // Posted by Clove.
    static let host = Notification.Name("com.kshvbgde.clove.shotput.host")
    static let command = Notification.Name("com.kshvbgde.clove.shotput.command")

    // Posted by Shotput.
    static let hello = Notification.Name("app.shotput.ext.hello")
    static let state = Notification.Name("app.shotput.ext.state")
    static let pinsDidChange = Notification.Name("app.shotput.ext.pinsDidChange")
    static let didPin = Notification.Name("app.shotput.ext.didPin")
    static let dragCapture = Notification.Name("app.shotput.ext.dragCapture")
    static let showPinsNote = Notification.Name("app.shotput.ext.showPins")

    /// Hosted or not any more, inside Shotput.
    static let didChange = Notification.Name("ShotputCloveHostDidChange")

    /// Clove has Shotput's tab, and its island is where pins are dropped and shown. Shotput's own
    /// island stays away. Only while pins go to the notch: pins in the menu bar never needed it.
    static var isHosted: Bool { cloveHosts && Settings.shared.pinTarget == .notch }

    private static var cloveHosts = false {
        didSet {
            guard cloveHosts != oldValue else { return }
            NotificationCenter.default.post(name: didChange, object: nil)
        }
    }

    /// The capture a preview is dragging, kept until it's dropped somewhere, so Clove can have it
    /// pinned as a capture instead of as a file.
    private static var draggedCapture: Capture?
    private static var observers: [Any] = []

    static func start() {
        guard observers.isEmpty else { return }
        let center = DistributedNotificationCenter.default()
        observers.append(center.addObserver(forName: host, object: nil, queue: .main) { note in
            let on = note.object as? String == "on"
            MainActor.assumeIsolated {
                cloveHosts = on
                // Answered either way, so Clove knows Shotput is up and listening.
                postState()
            }
        })
        observers.append(center.addObserver(forName: command, object: nil, queue: .main) { note in
            guard let command = note.object as? String else { return }
            MainActor.assumeIsolated { perform(command) }
        })
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main
        ) { note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard app?.bundleIdentifier == cloveBundleID else { return }
            // Clove quit or crashed: Shotput's own island comes back at once.
            MainActor.assumeIsolated { cloveHosts = false }
        })
        observers.append(NotificationCenter.default.addObserver(forName: PinStore.didChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { post(pinsDidChange) }
        })
        // Settings decide whether drops come to the notch at all.
        observers.append(NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { postStateIfChanged() }
        })
        // A Clove already running answers with `host`.
        post(hello)
    }

    // MARK: Telling Clove

    private static var lastState: String?

    /// "notch:files" takes anything dragged, "notch" only Shotput's own previews, "menuBar" nothing.
    private static var currentState: String {
        guard Settings.shared.pinTarget == .notch else { return "menuBar" }
        return Settings.shared.pinsDraggedFiles ? "notch:files" : "notch"
    }

    private static func postState() {
        lastState = currentState
        post(state, currentState)
        NotificationCenter.default.post(name: didChange, object: nil)
    }

    private static func postStateIfChanged() {
        guard cloveHosts, currentState != lastState else { return }
        postState()
    }

    static func pinned(_ newest: PinStore.Pin) {
        guard cloveHosts else { return }
        post(didPin, newest.id.uuidString)
    }

    /// A preview started being dragged. Returns false when Shotput's own island should take it.
    static func beginDragging(_ capture: Capture) -> Bool {
        guard isHosted else { return false }
        draggedCapture = capture
        post(dragCapture, capture.id.uuidString)
        return true
    }

    /// The menu bar icon's click opens the pins in Clove. Returns false when Shotput has them.
    static func showPins() -> Bool {
        guard isHosted else { return false }
        post(showPinsNote)
        return true
    }

    private static func post(_ name: Notification.Name, _ object: String? = nil) {
        DistributedNotificationCenter.default().postNotificationName(name, object: object, userInfo: nil, deliverImmediately: true)
    }

    // MARK: Doing what Clove asks

    /// Only what puts interactive UI on screen, or changes Shotput's own pins. Never a silent
    /// full-screen capture: any app can post this notification, and could use it to read the
    /// screen.
    private static func perform(_ command: String) {
        let parts = command.split(separator: ":", maxSplits: 1).map(String.init)
        let argument = parts.count > 1 ? UUID(uuidString: parts[1]) : nil
        let store = PinStore.shared
        switch parts.first {
        case "area": HotAction.area.perform()
        case "window": HotAction.window.perform()
        case "text": HotAction.text.perform()
        case "settings":
            NSApp.activate()
            NSApp.sendAction(Selector(("showSettings:")), to: nil, from: nil)
        case "open":
            guard let pin = store.pins.first(where: { $0.id == argument }) else { return }
            NSApp.activate()
            store.open(pin)
        case "remove":
            guard let pin = store.pins.first(where: { $0.id == argument }) else { return }
            store.remove(pin)
        case "removeAll":
            store.removeAll()
        case "import":
            Task { await store.importInbox() }
        case "pinCapture":
            guard let capture = draggedCapture, capture.id == argument else { return }
            draggedCapture = nil
            if store.pin(capture) { NotificationCenter.default.post(name: .shotputDidPin, object: nil) }
        default:
            break
        }
    }
}
