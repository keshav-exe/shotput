import AppKit
import Carbon.HIToolbox

/// A key plus modifiers. Stored in defaults and registered as a system-wide hotkey.
struct Shortcut: Codable, Equatable {
    var keyCode: UInt16
    /// `NSEvent.ModifierFlags` raw value, limited to command, option, control, and shift.
    var modifiers: UInt

    static let none = Shortcut(keyCode: .max, modifiers: 0)
    static let allowedFlags: NSEvent.ModifierFlags = [.command, .option, .control, .shift]

    init(keyCode: UInt16, modifiers: UInt) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    init(keyCode: Int, _ flags: NSEvent.ModifierFlags) {
        self.init(keyCode: UInt16(keyCode), modifiers: flags.intersection(Self.allowedFlags).rawValue)
    }

    var isSet: Bool { keyCode != .max }
    var flags: NSEvent.ModifierFlags { NSEvent.ModifierFlags(rawValue: modifiers) }

    var carbonModifiers: UInt32 {
        var result = 0
        if flags.contains(.command) { result |= cmdKey }
        if flags.contains(.option) { result |= optionKey }
        if flags.contains(.control) { result |= controlKey }
        if flags.contains(.shift) { result |= shiftKey }
        return UInt32(result)
    }

    var display: String {
        guard isSet else { return "" }
        var symbols = ""
        if flags.contains(.control) { symbols += "⌃" }
        if flags.contains(.option) { symbols += "⌥" }
        if flags.contains(.shift) { symbols += "⇧" }
        if flags.contains(.command) { symbols += "⌘" }
        return symbols + keyName
    }

    var keyName: String {
        if let special = Self.specialKeys[Int(keyCode)] { return special }
        // Ask the current layout what this key prints, so the label is right on any keyboard.
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else {
            return "Key \(keyCode)"
        }
        let layout = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue() as Data
        var deadKeys: UInt32 = 0
        var length = 0
        var characters = [UniChar](repeating: 0, count: 4)
        let status = layout.withUnsafeBytes { bytes in
            UCKeyTranslate(
                bytes.bindMemory(to: UCKeyboardLayout.self).baseAddress, keyCode, UInt16(kUCKeyActionDisplay), 0,
                UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysBit), &deadKeys, 4, &length, &characters
            )
        }
        guard status == noErr, length > 0 else { return "Key \(keyCode)" }
        return String(utf16CodeUnits: characters, count: length).uppercased()
    }

    private static let specialKeys: [Int: String] = [
        kVK_Return: "↩", kVK_Tab: "⇥", kVK_Space: "Space", kVK_Delete: "⌫", kVK_Escape: "⎋",
        kVK_ForwardDelete: "⌦", kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_DownArrow: "↓", kVK_UpArrow: "↑",
        kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟", kVK_ANSI_KeypadEnter: "⌤",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6", kVK_F7: "F7",
        kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12", kVK_F13: "F13",
        kVK_F14: "F14", kVK_F15: "F15", kVK_F16: "F16", kVK_F17: "F17", kVK_F18: "F18", kVK_F19: "F19",
        kVK_F20: "F20",
    ]

    /// Function keys make fine shortcuts on their own. Everything else needs a real modifier.
    var isAcceptable: Bool {
        let name = Self.specialKeys[Int(keyCode)] ?? ""
        let isFunctionKey = name.hasPrefix("F") && name.count > 1
        return isFunctionKey || !flags.isDisjoint(with: [.command, .option, .control])
    }
}

/// Things a shortcut, a mouse button, or a URL can trigger.
enum HotAction: String, CaseIterable, Identifiable {
    case area, areaAnnotate, window, screen, annotateLast, repeatArea, text, annotateClipboard, toolbar, pinFiles
    case scroll, timer, history

    var id: String { rawValue }

    var title: String {
        switch self {
        case .area: L("Capture area")
        case .areaAnnotate: L("Capture area and annotate")
        case .window: L("Capture window")
        case .screen: L("Capture screen")
        case .annotateLast: L("Annotate last capture")
        case .repeatArea: L("Repeat last area")
        case .text: L("Copy text from area")
        case .annotateClipboard: L("Annotate clipboard image")
        case .toolbar: L("Capture bar")
        case .pinFiles: L("Pin selected files")
        case .scroll: L("Capture a scrolling area")
        case .timer: L("Capture area after a timer")
        case .history: L("Capture history")
        }
    }

    var icon: Icon {
        switch self {
        case .area: .capture
        case .areaAnnotate: .annotate
        case .window: .window
        case .screen: .screen
        case .annotateLast: .clock
        case .repeatArea: .refresh
        case .text: .readText
        case .annotateClipboard: .clipboard
        case .toolbar: .toolbar
        case .pinFiles: .pin
        case .scroll: .scroll
        case .timer: .timer
        case .history: .history
        }
    }

    /// One line on what the action does, for Settings and the welcome guide.
    var detail: String {
        switch self {
        case .area: L("Drag an area. It is on the clipboard when you let go.")
        case .areaAnnotate: L("Same, then the editor opens where you captured.")
        case .window: L("Click a window to get it alone, with clean corners.")
        case .screen: L("The whole display under the pointer.")
        case .annotateLast: L("Opens the most recent capture in the editor.")
        case .repeatArea: L("Captures the same area as last time, with no selection.")
        case .text: L("Drag over any text and it is copied as text.")
        case .annotateClipboard: L("Opens the image on the clipboard in the editor.")
        case .toolbar: L("Shotput’s captures and macOS’s own recorder, in one bar.")
        case .pinFiles: L("Pins what’s selected in Finder, and sends it flying to your pins.")
        case .scroll: L("Pick an area and scroll it. The whole page comes out as one image.")
        case .timer: L("Pick an area, get a menu or hover ready, and it’s captured after the count.")
        case .history: L("Every recent capture, ready to copy, drag or annotate again.")
        }
    }

    var defaultShortcut: Shortcut {
        let hyper: NSEvent.ModifierFlags = [.control, .option, .command]
        return switch self {
        case .area: Shortcut(keyCode: kVK_ANSI_A, hyper)
        case .areaAnnotate: Shortcut(keyCode: kVK_ANSI_D, hyper)
        case .window: Shortcut(keyCode: kVK_ANSI_W, hyper)
        case .screen: Shortcut(keyCode: kVK_ANSI_S, hyper)
        case .annotateLast: Shortcut(keyCode: kVK_ANSI_E, hyper)
        case .text: Shortcut(keyCode: kVK_ANSI_T, hyper)
        case .pinFiles: Shortcut(keyCode: kVK_ANSI_P, hyper)
        case .scroll: Shortcut(keyCode: kVK_ANSI_L, hyper)
        case .history: Shortcut(keyCode: kVK_ANSI_H, hyper)
        case .repeatArea, .annotateClipboard, .toolbar, .timer: .none
        }
    }

    @MainActor
    func perform() {
        let coordinator = CaptureCoordinator.shared
        switch self {
        case .area: coordinator.capture(.area)
        case .areaAnnotate: coordinator.capture(.area, for: .annotate)
        case .window: coordinator.capture(.window)
        case .screen: coordinator.capture(.screen)
        case .annotateLast: coordinator.annotateLast()
        case .repeatArea: coordinator.repeatLastArea()
        case .text: coordinator.capture(.area, for: .text)
        case .annotateClipboard: coordinator.annotateClipboard()
        case .toolbar: CaptureBar.shared.toggle()
        case .pinFiles: FinderBridge.shared.pinSelection()
        case .scroll: coordinator.capture(.area, for: .scroll)
        case .timer: coordinator.capture(.area, for: .timer)
        case .history: CaptureHistory.shared.toggle()
        }
    }
}

/// System-wide hotkeys through Carbon. Event driven, needs no Accessibility permission, and costs
/// nothing while idle. Synthetic keystrokes from Logi Options+ arrive the same way as real ones.
final class HotKeyCenter {
    static let shared = HotKeyCenter(signature: 0x5348_5054)

    /// Tells this center's keys from another's: each center numbers its keys from 1.
    private let signature: OSType

    init(signature: OSType) {
        self.signature = signature
    }

    private var handlers: [UInt32: () -> Void] = [:]
    /// Indexes of bindings another app already holds, from the last `register`.
    private(set) var takenIndexes: Set<Int> = []
    private var references: [EventHotKeyRef] = []
    private var eventHandler: EventHandlerRef?
    /// When each key last fired. Logi Options+ and similar utilities often send a button's
    /// keystroke twice, and a held key repeats; the copy would close the selection the first opened.
    private var lastFired: [UInt32: TimeInterval] = [:]
    private static let repeatWindow: TimeInterval = 0.4

    deinit {
        unregisterAll()
        if let eventHandler { RemoveEventHandler(eventHandler) }
    }

    func register(_ bindings: [(shortcut: Shortcut, action: () -> Void)]) {
        unregisterAll()
        installHandlerIfNeeded()
        for (index, binding) in bindings.enumerated() where binding.shortcut.isSet {
            let id = UInt32(index + 1)
            var reference: EventHotKeyRef?
            let status = RegisterEventHotKey(
                UInt32(binding.shortcut.keyCode), binding.shortcut.carbonModifiers,
                EventHotKeyID(signature: signature, id: id), GetEventDispatcherTarget(), 0, &reference
            )
            if status == noErr, let reference {
                references.append(reference)
                handlers[id] = binding.action
            } else if status == OSStatus(eventHotKeyExistsErr) {
                takenIndexes.insert(index)
            }
        }
    }

    func unregisterAll() {
        takenIndexes.removeAll()
        references.forEach { UnregisterEventHotKey($0) }
        references.removeAll()
        handlers.removeAll()
        lastFired.removeAll()
    }

    private func installHandlerIfNeeded() {
        guard eventHandler == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetEventDispatcherTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            let status = GetEventParameter(
                event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                MemoryLayout<EventHotKeyID>.size, nil, &id
            )
            guard status == noErr else { return status }
            let center = Unmanaged<HotKeyCenter>.fromOpaque(context).takeUnretainedValue()
            guard id.signature == center.signature, let handler = center.handlers[id.id] else { return OSStatus(eventNotHandledErr) }
            let now = ProcessInfo.processInfo.systemUptime
            if let last = center.lastFired[id.id], now - last < HotKeyCenter.repeatWindow { return noErr }
            center.lastFired[id.id] = now
            handler()
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &eventHandler)
    }

    /// Registers every action's current shortcut.
    @MainActor
    static func reload() {
        let shortcuts = Settings.shared.shortcuts
        shared.register(HotAction.allCases.map { action in
            (shortcuts[action] ?? action.defaultShortcut, { MainActor.assumeIsolated { action.perform() } })
        })
    }

    /// Actions whose shortcut another app registered first, so Shotput never hears it.
    static var takenActions: [HotAction] {
        shared.takenIndexes.sorted().map { HotAction.allCases[$0] }
    }
}
