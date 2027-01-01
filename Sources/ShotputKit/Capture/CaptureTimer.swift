import AppKit
import Carbon.HIToolbox
import SwiftUI

/// Counts down over the area that was picked, then captures it as it is by then, so a menu or a
/// hover state can be got ready. The count lets clicks through and is never in the picture.
@MainActor
final class CaptureTimer {
    static let shared = CaptureTimer()
    static let lengths = [3, 5, 10]

    private var countdown: Timer?
    private var panel: NSPanel?
    private var model: CountdownModel?
    /// Esc, heard over whatever app is in front.
    private let keys = HotKeyCenter(signature: 0x5350_544D)

    var isActive: Bool { countdown != nil }

    func begin(_ region: CaptureRegion, appName: String?) {
        cancel()
        let model = CountdownModel(total: Settings.shared.timerSeconds)
        self.model = model
        show(model, over: region)
        keys.register([(Shortcut(keyCode: kVK_Escape, []), { MainActor.assumeIsolated { CaptureTimer.shared.cancel() } })])

        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let model = self.model else { return }
                model.left -= 1
                guard model.left <= 0 else { return }
                self.cancel()
                self.capture(region, appName: appName)
            }
        }
        // An open menu runs its own loop, which the default mode would sit out.
        RunLoop.main.add(timer, forMode: .common)
        countdown = timer
    }

    func cancel() {
        countdown?.invalidate()
        countdown = nil
        keys.unregisterAll()
        panel?.orderOut(nil)
        panel = nil
        model = nil
    }

    private func capture(_ region: CaptureRegion, appName: String?) {
        Task {
            let frame = region.screen.frame
            let local = region.rect.offsetBy(dx: -frame.minX, dy: -frame.minY).intersection(CGRect(origin: .zero, size: frame.size))
            guard !local.isEmpty, let shot = try? await ScreenCapturer.stills(only: region.screen).first,
                  let image = shot.crop(local) else {
                HUD.show(L("That display has gone"), icon: .warning)
                return
            }
            let capture = Capture(image: image, scale: shot.scale, screenRect: region.rect, screen: region.screen)
            capture.appName = region.window?.ownerName ?? appName
            CaptureCoordinator.shared.deliver(capture)
        }
    }

    private func show(_ model: CountdownModel, over region: CaptureRegion) {
        // Room for the count around a small area, without leaving the display.
        let wanted = region.rect.insetBy(dx: -4, dy: -4)
            .union(CGRect(x: region.rect.midX - 60, y: region.rect.midY - 60, width: 120, height: 120))
        let frame = wanted.intersection(region.screen.frame)
        let outline = CGRect(
            x: region.rect.minX - frame.minX, y: frame.maxY - region.rect.maxY,
            width: region.rect.width, height: region.rect.height
        )
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.contentView = NSHostingView(rootView: CountdownView(model: model, outline: outline))
        panel.setFrame(frame, display: true)
        panel.orderFrontRegardless()
        self.panel = panel
    }
}

public final class CountdownModel: ObservableObject {
    let total: Int
    @Published var left: Int

    public init(total: Int) {
        self.total = total
        left = total
    }
}

public struct CountdownView: View {
    @ObservedObject var model: CountdownModel
    /// The area being captured, from the view's top-left corner.
    let outline: CGRect
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(model: CountdownModel, outline: CGRect) {
        self.model = model
        self.outline = outline
    }

    public var body: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .strokeBorder(.white, lineWidth: 2)
                .shadow(color: .black.opacity(0.5), radius: 2)
                .frame(width: outline.width + 4, height: outline.height + 4)
                .offset(x: outline.minX - 2, y: outline.minY - 2)
            ZStack {
                Circle()
                    .trim(from: 0, to: CGFloat(model.left) / CGFloat(max(model.total, 1)))
                    .stroke(.white, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .padding(6)
                Text("\(model.left)")
                    .font(.system(size: 34, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText(countsDown: true))
            }
            .foregroundStyle(.white)
            .frame(width: 84, height: 84)
            .background(.black.opacity(0.6), in: .circle)
            .animation(reduceMotion ? nil : .snappy(duration: 0.3), value: model.left)
            .position(x: outline.midX, y: outline.midY)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement()
        .accessibilityLabel(L("Capturing soon"))
        .accessibilityValue("\(model.left)")
    }
}
