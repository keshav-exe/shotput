import AppKit
import SwiftUI

@MainActor
final class ScrollControls {
    private let model = Model()
    private var panels: [NSPanel] = []

    init(region: CaptureRegion, done: @escaping () -> Void, cancel: @escaping () -> Void) {
        let size = CGSize(width: 276, height: 64)
        let controlFrame = Self.placement(size: size, region: region)
        let control = Self.panel(frame: controlFrame)
        control.level = .screenSaver + 1
        control.contentView = ControlHost(rootView: Controls(model: model, done: done, cancel: cancel))
        for screen in NSScreen.screens {
            let frame = screen.frame
            let panel = Self.panel(frame: frame)
            panel.ignoresMouseEvents = true
            let cutout = screen.displayID == region.screen.displayID
                ? region.rect.offsetBy(dx: -frame.minX, dy: -frame.minY).intersection(CGRect(origin: .zero, size: frame.size))
                : .null
            panel.contentView = Shade(frame: CGRect(origin: .zero, size: frame.size), cutout: cutout)
            panels.append(panel)
        }
        panels.append(control)
        for panel in panels { panel.orderFrontRegardless() }
    }

    func update(height: Int, preview: CGImage?, lost: Bool) {
        if model.height != height { model.height = height }
        if model.lost != lost { model.lost = lost }
        if let preview { model.preview = preview }
    }

    func close() {
        for panel in panels { panel.orderOut(nil) }
        panels.removeAll()
    }

    private static func panel(frame: CGRect) -> NSPanel {
        let panel = PassivePanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .screenSaver
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        return panel
    }

    private static func placement(size: CGSize, region: CaptureRegion) -> CGRect {
        let gap: CGFloat = 12
        let rect = region.rect
        let visible = region.screen.visibleFrame.insetBy(dx: gap, dy: gap)
        let x = min(max(rect.midX - size.width / 2, visible.minX), visible.maxX - size.width)
        let y = min(max(rect.midY - size.height / 2, visible.minY), visible.maxY - size.height)
        let origins = [
            CGPoint(x: rect.maxX + gap, y: y),
            CGPoint(x: x, y: rect.minY - gap - size.height),
            CGPoint(x: rect.minX - gap - size.width, y: y),
            CGPoint(x: x, y: rect.maxY + gap)
        ]
        if let frame = origins.map({ CGRect(origin: $0, size: size) }).first(where: { visible.contains($0) }) {
            return frame
        }
        if let other = NSScreen.screens.filter({ $0.displayID != region.screen.displayID }).min(by: {
            hypot($0.frame.midX - rect.midX, $0.frame.midY - rect.midY) < hypot($1.frame.midX - rect.midX, $1.frame.midY - rect.midY)
        }) {
            let frame = other.visibleFrame
            return CGRect(x: frame.midX - size.width / 2, y: frame.minY + gap, width: size.width, height: size.height)
        }
        return CGRect(x: x, y: visible.minY, width: size.width, height: size.height)
    }

    private final class PassivePanel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    private final class ControlHost: NSHostingView<Controls> {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    private final class Shade: NSView {
        let cutout: CGRect

        init(frame: CGRect, cutout: CGRect) {
            self.cutout = cutout
            super.init(frame: frame)
        }

        required init?(coder: NSCoder) { nil }

        override func draw(_ dirtyRect: NSRect) {
            guard let context = NSGraphicsContext.current?.cgContext else { return }
            context.setFillColor(NSColor.black.withAlphaComponent(0.27).cgColor)
            context.addRect(bounds)
            if !cutout.isNull { context.addRect(cutout) }
            context.fillPath(using: .evenOdd)
            guard !cutout.isNull else { return }
            context.setStrokeColor(NSColor.black.withAlphaComponent(0.45).cgColor)
            context.setLineWidth(3)
            context.stroke(cutout.insetBy(dx: -1, dy: -1))
            context.setStrokeColor(NSColor.white.withAlphaComponent(0.86).cgColor)
            context.setLineWidth(1)
            context.stroke(cutout.insetBy(dx: -0.5, dy: -0.5))
        }
    }

    private final class Model: ObservableObject {
        @Published var height = 0
        @Published var preview: CGImage?
        @Published var lost = false
    }

    private struct Controls: View {
        @ObservedObject var model: Model
        var done: () -> Void
        var cancel: () -> Void

        var body: some View {
            HStack(spacing: 9) {
                thumbnail
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.height > 0
                         ? String(format: L("%@ px"), model.height.formatted())
                         : L("Starting capture…"))
                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    Text(model.lost ? L("Scroll slower") : L("Scroll to capture"))
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                .lineLimit(1)
                Spacer(minLength: 0)
                Button(action: done) {
                    Text(L("Done"))
                        .font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(.glassProminent)
                .controlSize(.regular)
                .disabled(model.height == 0)
                .help(L("Done (Return)"))
                Button(action: cancel) {
                    Image(systemName: Icon.close.rawValue)
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 23, height: 23)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityLabel(L("Cancel"))
                .help(L("Cancel (Esc)"))
            }
            .padding(.horizontal, 10)
            .frame(width: 276, height: 64)
            .glassEffect(.regular, in: .rect(cornerRadius: 20))
        }

        private var thumbnail: some View {
            ZStack {
                RoundedRectangle(cornerRadius: 7).fill(.primary.opacity(0.095))
                if let preview = model.preview {
                    Image(decorative: preview, scale: 1)
                        .resizable()
                        .scaledToFit()
                        .clipShape(.rect(cornerRadius: 2))
                        .padding(4)
                } else {
                    Image(systemName: Icon.scroll.rawValue)
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 49, height: 44)
            .accessibilityHidden(true)
        }
    }
}
