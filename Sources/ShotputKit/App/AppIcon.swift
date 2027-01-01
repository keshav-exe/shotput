import AppKit

/// Which icon Shotput wears: Gradient, the one built into the app, or Flat.
///
/// macOS has no alternate icons for Mac apps, so Flat is set on the Dock while Shotput runs, from
/// the two renders `Scripts/build.sh` bundles. The bundle itself is never touched: a custom icon
/// on it would break the code signature. Gradient hands the Dock back to the built-in icon, so
/// macOS draws its Default, Dark, Clear and Tinted looks itself.
///
/// Clove shows Shotput with the same icon. It reads the choice from Shotput's preferences and
/// hears `didChange`, with the style's name as its object, while both are running.
@MainActor
final class AppIcon: ObservableObject {
    enum Style: String, CaseIterable, Identifiable {
        case gradient, flat

        var id: Self { self }

        var title: String {
            switch self {
            case .gradient: L("Gradient")
            case .flat: L("Flat")
            }
        }
    }

    static let shared = AppIcon()
    static let key = "appIconStyle"
    /// Posted, distributed, for Clove.
    static let didChange = Notification.Name("app.shotput.ext.iconStyle")

    @Published var style: Style {
        didSet {
            guard style != oldValue else { return }
            UserDefaults.standard.set(style.rawValue, forKey: Self.key)
            apply()
            DistributedNotificationCenter.default().postNotificationName(
                Self.didChange, object: style.rawValue, userInfo: nil, deliverImmediately: true)
        }
    }

    /// The icon as it looks now, for Settings to show.
    @Published private(set) var image: NSImage

    /// Both renders of the Flat icon, or nil in a build made without Icon Composer.
    private let flat: (light: NSImage, dark: NSImage)?
    private var observers: [Any] = []
    /// Held on to because it's observed: AppKit makes a new one each time it's asked, and crashes
    /// the app if an observed one has gone away.
    private let process = NSRunningApplication.current

    var offersStyles: Bool { flat != nil }

    private init() {
        let image = { (name: String) in Bundle.main.url(forResource: name, withExtension: "png").flatMap(NSImage.init(contentsOf:)) }
        if let light = image("AppIcon-Flat"), let dark = image("AppIcon-Flat-Dark") {
            flat = (light, dark)
        } else {
            flat = nil
        }
        style = Style(rawValue: UserDefaults.standard.string(forKey: Self.key) ?? "") ?? .gradient
        // Not NSApp's: development tools render Settings before there is one.
        self.image = NSImage(named: NSImage.applicationIconName) ?? NSImage()
    }

    /// Puts the chosen icon on the Dock, and keeps Flat in step with Light and Dark.
    func start() {
        apply()
        guard observers.isEmpty else { return }
        // A Dock icon set while the app has no Dock tile is dropped when it gets one, so it's set
        // again each time a window brings the tile back.
        observers.append(process.observe(\.activationPolicy) { _, _ in
            Task { @MainActor in AppIcon.shared.apply() }
        })
        observers.append(NSApp.observe(\.effectiveAppearance) { _, _ in
            Task { @MainActor in AppIcon.shared.apply() }
        })
        // Icon & widget style can change without Light or Dark changing.
        for name in ["AppleInterfaceThemeChangedNotification", "AppleIconAppearanceThemeChangedNotification"] {
            observers.append(DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name(name), object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { AppIcon.shared.apply() }
            })
        }
    }

    /// The Flat render to show, or nil for the built-in icon.
    func flatImage(for style: Style) -> NSImage? {
        guard style == .flat, let flat else { return nil }
        return Self.wantsDarkIcons ? flat.dark : flat.light
    }

    /// How each style looks, for the picker.
    func preview(of style: Style) -> NSImage {
        flatImage(for: style) ?? NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)
    }

    private func apply() {
        let icon = flatImage(for: style)
        // nil gives the Dock back to the bundle's icon, every look of it.
        NSApp.applicationIconImage = icon
        image = icon ?? NSApp.applicationIconImage
    }

    /// Whether macOS draws icons dark. Icon & widget style is Regular, Clear or Tinted, each
    /// Light, Dark or Automatic (following Dark Mode). Never set, it's Default: light icons,
    /// even in Dark Mode. Clear and Tinted get the Flat render of the same brightness.
    private static var wantsDarkIcons: Bool {
        let theme = UserDefaults.standard.string(forKey: "AppleIconAppearanceTheme") ?? ""
        if theme.hasSuffix("Dark") { return true }
        if theme.hasSuffix("Automatic") {
            let appearance: NSAppearance? = NSApp?.effectiveAppearance ?? .currentDrawing()
            return appearance?.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        }
        return false
    }
}
