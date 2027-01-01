// Offscreen checks for the parts that normally need a screen: the editor window and the selection
// overlay. Nothing here is ordered on screen. Views are driven with synthetic mouse events and
// rendered straight into bitmaps.
import AppKit
import CoreImage
import SwiftUI
@testable import ShotputKit

private var failures = 0

private func expect(_ condition: Bool, _ label: String) {
    print(condition ? "  ok    \(label)" : "  FAIL  \(label)")
    if !condition { failures += 1 }
}

@MainActor
private func mouse(_ type: NSEvent.EventType, _ view: NSView, _ point: CGPoint, flags: NSEvent.ModifierFlags = [], clicks: Int = 1) -> NSEvent {
    NSEvent.mouseEvent(
        with: type, location: view.convert(point, to: nil), modifierFlags: flags, timestamp: 0,
        windowNumber: view.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1
    )!
}

@MainActor
private func drag(_ view: NSView, from a: CGPoint, to b: CGPoint, flags: NSEvent.ModifierFlags = [], release: Bool = true) {
    view.mouseDown(with: mouse(.leftMouseDown, view, a, flags: flags))
    for step in 1 ... 8 {
        view.mouseDragged(with: mouse(.leftMouseDragged, view, a + (b - a) * (CGFloat(step) / 8), flags: flags))
    }
    if release { view.mouseUp(with: mouse(.leftMouseUp, view, b, flags: flags)) }
}

@MainActor
private func click(_ view: NSView, at point: CGPoint, clicks: Int = 1) {
    view.mouseDown(with: mouse(.leftMouseDown, view, point, clicks: clicks))
    view.mouseUp(with: mouse(.leftMouseUp, view, point, clicks: clicks))
}

/// One pixel's alpha, 0 to 255, counting from the top-left.
private func alpha(of image: CGImage, x: Int, y: Int) -> UInt8 {
    var pixel = [UInt8](repeating: 0, count: 4)
    let ctx = CGContext(
        data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.draw(image, in: CGRect(x: -x, y: y - image.height + 1, width: image.width, height: image.height))
    return pixel[3]
}

private func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.4)) }

/// A fake app screenshot with a sidebar, a toolbar, text rows, and a button.
private func mockScreenshot(size: CGSize, scale: CGFloat) -> CGImage {
    bitmap(width: Int(size.width * scale), height: Int(size.height * scale)) { ctx in
        ctx.translateBy(x: 0, y: size.height * scale)
        ctx.scaleBy(x: scale, y: -scale)
        ctx.setFillColor(rgb(0xFFFFFF))
        ctx.fill(CGRect(origin: .zero, size: size))
        ctx.setFillColor(rgb(0xF1F0ED))
        ctx.fill(CGRect(x: 0, y: 0, width: 150, height: size.height))
        ctx.fill(CGRect(x: 150, y: 0, width: size.width - 150, height: 44))
        for row in 0 ..< 9 {
            ctx.setFillColor(rgb(0xA6A29A))
            ctx.fill(CGRect(x: 18, y: 64 + CGFloat(row) * 26, width: 90 + CGFloat(row % 3) * 14, height: 8))
            ctx.setFillColor(rgb(0x2B2A26, 0.75))
            ctx.fill(CGRect(x: 180, y: 76 + CGFloat(row) * 24, width: 300 - CGFloat(row % 4) * 46, height: 7))
        }
        ctx.setFillColor(rgb(0x1F6FE5))
        ctx.addPath(CGPath(roundedRect: CGRect(x: 470, y: 290, width: 110, height: 32), cornerWidth: 8, cornerHeight: 8, transform: nil))
        ctx.fillPath()
    }
}

// MARK: Editor

@MainActor
func editorHarness(to path: String) {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    for key in ["editor.toolName", "editor.styles", "editor.snapsToEdges", "NSToolbar Configuration editor.markup"] {
        UserDefaults.standard.removeObject(forKey: key)
    }

    let capture = Capture(image: mockScreenshot(size: CGSize(width: 620, height: 360), scale: 2), scale: 2)
    let controller = EditorWindowController(capture: capture)
    controller.layOut()
    guard let window = controller.window else { fatalError("no window") }
    let canvas = controller.canvas
    let model = controller.model
    settle()

    print("editor")
    expect(canvas.frame.size == CGSize(width: 620, height: 360), "canvas matches the image's point size")
    expect(model.tool == .arrow, "opens on the arrow tool")

    drag(canvas, from: CGPoint(x: 400, y: 250), to: CGPoint(x: 468, y: 300))
    expect(model.annotations.count == 1 && model.selectedID == model.annotations[0].id, "dragging draws an arrow and selects it")

    click(canvas, at: CGPoint(x: 560, y: 120))
    expect(model.annotations.count == 1, "a bare click with a shape tool adds nothing")
    expect(!model.canRedo && model.canUndo, "and leaves no stray undo step")

    model.setTool(.rectangle)
    drag(canvas, from: CGPoint(x: 172, y: 64), to: CGPoint(x: 490, y: 132))
    model.setTool(.ellipse)
    model.setColor(.green)
    drag(canvas, from: CGPoint(x: 6, y: 50), to: CGPoint(x: 140, y: 110), flags: .shift)
    if case let .ellipse(rect)? = model.annotations.last?.kind {
        expect(abs(rect.width - rect.height) < 0.01, "shift constrains an ellipse to a circle")
    } else {
        expect(false, "ellipse was created")
    }

    model.setTool(.counter)
    model.setColor(.blue)
    click(canvas, at: CGPoint(x: 164, y: 80))
    click(canvas, at: CGPoint(x: 164, y: 200))
    let numbers = model.annotations.compactMap { annotation -> Int? in
        if case let .counter(_, number) = annotation.kind { return number }
        return nil
    }
    expect(numbers == [1, 2], "step numbers count up")

    model.setTool(.redact)
    drag(canvas, from: CGPoint(x: 196, y: 186), to: CGPoint(x: 420, y: 250))
    expect(model.annotations.last?.tool == .redact, "dragging over empty space redacts")
    model.setTool(.highlight)
    model.setColor(.yellow)
    drag(canvas, from: CGPoint(x: 176, y: 142), to: CGPoint(x: 400, y: 160))

    model.setTool(.pen)
    model.setColor(.violet)
    canvas.mouseDown(with: mouse(.leftMouseDown, canvas, CGPoint(x: 20, y: 300)))
    for i in 1 ... 30 {
        let p = CGPoint(x: 20 + CGFloat(i) * 4, y: 300 + sin(CGFloat(i) / 3) * 12)
        canvas.mouseDragged(with: mouse(.leftMouseDragged, canvas, p))
    }
    canvas.mouseUp(with: mouse(.leftMouseUp, canvas, CGPoint(x: 140, y: 300)))

    let redactID = model.annotations.first { $0.tool == .redact }?.id
    model.setTool(.arrow)
    click(canvas, at: CGPoint(x: 300, y: 220))
    expect(model.selectedID == redactID, "a click inside a solid mark selects it")
    drag(canvas, from: CGPoint(x: 300, y: 220), to: CGPoint(x: 300, y: 224), flags: .command)
    expect(model.annotations.first { $0.id == redactID }?.frame.minY == 190, "and once selected it drags")
    model.undo()

    // Text: click to start, type, commit. It lands on top of the redaction rather than moving it.
    model.setTool(.text)
    model.setColor(.red)
    let beforeText = model.annotations.count
    canvas.mouseDown(with: mouse(.leftMouseDown, canvas, CGPoint(x: 330, y: 232)))
    if let editor = canvas.subviews.compactMap({ $0 as? NSTextView }).first {
        editor.string = "Wrong colour"
        canvas.commitText()
        expect(model.annotations.count == beforeText + 1, "typed text becomes a label")
        expect(model.annotations.last?.style.text == .pill, "labels are filled by default")
    } else {
        expect(false, "clicking with the text tool opens an inline editor")
    }

    // Moving: grab the arrow by its shaft.
    model.setTool(.arrow)
    let arrowID = model.annotations[0].id
    let before = model.annotations[0].endpoints!
    drag(canvas, from: CGPoint(x: 434, y: 275), to: CGPoint(x: 444, y: 265), flags: .command)
    let after = model.annotations[0].endpoints!
    expect(model.annotations[0].id == arrowID && abs(after.from.x - before.from.x - 10) < 0.01
        && abs(after.from.y - before.from.y + 10) < 0.01, "dragging an existing mark moves it")
    expect(model.annotations.count == beforeText + 1, "moving a mark does not draw a new one")

    // Undo and redo.
    let count = model.annotations.count
    model.undo()
    expect(model.annotations[0].endpoints!.from == before.from, "undo restores the move in one step")
    model.undo()
    expect(model.annotations.count == count - 1, "undo removes the last mark")
    model.redo()
    model.redo()
    expect(model.annotations.count == count && model.annotations[0].endpoints!.from == after.from, "redo brings both back")

    // Style applies to the selection.
    click(canvas, at: CGPoint(x: 444, y: 265))
    expect(model.selectedID == arrowID, "clicking a mark selects it")
    model.setStyle { $0.size = 10 }
    expect(model.annotations[0].style.size == 10, "changing size restyles the selection")
    model.setStyle { $0.arrow = .double; $0.curved = true }
    expect(model.annotations[0].style.arrow == .double && model.annotations[0].bend != nil,
           "arrow style and the curved toggle reshape the selected arrow")
    model.undo()
    expect(model.annotations[0].style.arrow == .tapered && model.annotations[0].bend == nil, "and undo takes that back in one step")
    model.setColor(.teal, coalesce: "picker")
    model.setColor(.pink, coalesce: "picker")
    model.undo()
    expect(model.annotations[0].color == .red, "dragging through the colour picker undoes as one step")
    model.selectedID = nil
    expect(model.style(for: .arrow).size == 10, "the tool remembers the last size picked")

    // Colour, line width, and the rest carry from tool to tool where they mean the same thing.
    model.setColor(.yellow)
    model.setTool(.rectangle)
    expect(model.style.color == .yellow, "a colour picked for the arrow carries to the rectangle")
    expect(model.style.size == 10, "and so does its line width")
    model.setStyle { $0.size = 3; $0.shadow = false }
    expect(model.style(for: .arrow).size == 3 && model.style(for: .pen).size == 3, "a line width set on a rectangle reaches the arrow and pen")
    expect(model.style(for: .text).size != 3 && model.style(for: .counter).size != 3, "but never becomes a font size or a step number's size")
    expect(!model.style(for: .text).shadow, "the shadow switch carries too")
    expect(model.style(for: .highlight).color == .yellow && model.style(for: .redact).color == .black,
           "the highlighter and redaction keep their own colours")
    model.setTool(.highlight)
    model.setColor(.green)
    expect(model.style(for: .arrow).color == .yellow, "and a highlighter colour stays with the highlighter")
    model.setTool(.arrow)
    model.setColor(.red)
    model.setStyle { $0.size = 10; $0.shadow = true }

    // [ and ] step through the size presets.
    model.stepSize(up: true)
    expect(model.style.size == 12, "] steps the size up to the next preset")
    model.stepSize(up: false)
    model.stepSize(up: false)
    expect(model.style.size == 8, "[ steps it down")
    model.setStyle { $0.size = 10 }

    // Nudging with the arrow keys undoes as one step.
    click(canvas, at: CGPoint(x: 444, y: 265))
    let nudgeStart = model.annotations[0].endpoints!.from
    let nudgeUndoDepth = model.canUndo
    for _ in 0 ..< 5 { model.nudgeSelection(by: CGPoint(x: 1, y: 0)) }
    expect(model.annotations[0].endpoints!.from.x == nudgeStart.x + 5, "arrow keys nudge the selection")
    model.undo()
    expect(model.annotations[0].endpoints!.from == nudgeStart && model.canUndo == nudgeUndoDepth, "five nudges undo as one step")

    // ⌘D duplicates the selection, a little offset, and selects the copy.
    click(canvas, at: CGPoint(x: 444, y: 265))
    let beforeDuplicate = model.annotations.count
    canvas.duplicate(nil)
    expect(model.annotations.count == beforeDuplicate + 1 && model.selectedID != arrowID, "⌘D duplicates the selected mark and selects the copy")
    expect(model.selected?.endpoints?.from == nudgeStart + CGPoint(x: 12, y: 12), "the copy sits a little down and right")
    model.undo()
    expect(model.annotations.count == beforeDuplicate, "and undo removes the copy")

    // Option-drag leaves the original and moves a copy; an option-click alone adds nothing.
    model.setTool(.select)
    drag(canvas, from: CGPoint(x: 444, y: 265), to: CGPoint(x: 464, y: 265), flags: .option)
    expect(model.annotations.count == beforeDuplicate + 1, "option-drag makes a copy")
    expect(model.annotations.first { $0.id == arrowID }?.endpoints?.from == nudgeStart, "and leaves the original where it was")
    model.undo()
    canvas.mouseDown(with: mouse(.leftMouseDown, canvas, CGPoint(x: 444, y: 265), flags: .option))
    canvas.mouseUp(with: mouse(.leftMouseUp, canvas, CGPoint(x: 444, y: 265), flags: .option))
    expect(model.annotations.count == beforeDuplicate && model.selectedID == arrowID, "an option-click without a drag copies nothing")
    model.selectedID = nil
    model.setTool(.arrow)

    // Typing undo belongs to the text field alone, so Esc and then ⌘Z can't reach a freed field.
    model.setTool(.text)
    canvas.mouseDown(with: mouse(.leftMouseDown, canvas, CGPoint(x: 60, y: 60)))
    if let editor = canvas.subviews.compactMap({ $0 as? NSTextView }).first {
        editor.insertText("Typo", replacementRange: NSRange(location: NSNotFound, length: 0))
        expect(editor.undoManager != nil && editor.undoManager !== canvas.window?.undoManager,
               "a text field keeps its typing undo to itself")
        canvas.commitText()
        expect(canvas.window?.undoManager?.canUndo != true, "closing it leaves nothing behind on the window's undo stack")
        let marksBefore = model.annotations.count
        canvas.undo(nil)
        expect(model.annotations.count == marksBefore - 1, "⌘Z after closing a text field undoes the label, without crashing")
    } else {
        expect(false, "the text tool opens an editor for the undo check")
    }
    model.setTool(.arrow)

    // Per-tool styles and the new tools.
    model.setTool(.rectangle)
    model.setStyle { $0.fill = .tinted; $0.dashed = true; $0.cornerRadius = 16 }
    drag(canvas, from: CGPoint(x: 520, y: 150), to: CGPoint(x: 610, y: 200))
    expect(model.annotations.last?.style.fill == .tinted && model.annotations.last?.style.dashed == true,
           "a new rectangle takes the tool's style")
    model.setTool(.filledRectangle)
    drag(canvas, from: CGPoint(x: 500, y: 20), to: CGPoint(x: 600, y: 40))
    expect(model.annotations.last?.tool == .filledRectangle, "the filled rectangle tool draws a solid box")
    let beforeFills = Set(model.annotations.map(\.id))
    // The mark just drawn is still selected: its fill and the next shape's have to agree.
    model.setStyle { $0.fill = .outline }
    expect(model.selected?.style.fill == .outline && model.tool == .rectangle, "outlining a solid box moves on to the rectangle tool")
    model.setTool(.rectangle)
    model.setStyle { $0.fill = .outline }
    drag(canvas, from: CGPoint(x: 505, y: 50), to: CGPoint(x: 590, y: 62))
    model.setStyle { $0.fill = .solid }
    model.setStyle { $0.fill = .outline }
    drag(canvas, from: CGPoint(x: 505, y: 74), to: CGPoint(x: 590, y: 88))
    expect(model.annotations.last?.style.fill == .outline, "after solid and back to outline, the next box is an outline")
    model.setTool(.rectangle)
    drag(canvas, from: CGPoint(x: 505, y: 100), to: CGPoint(x: 590, y: 114))
    expect(model.annotations.last?.style.fill == .outline, "and so is one drawn after picking the tool again")
    model.selectedID = nil
    model.setStyle { $0.fill = .solid }
    expect(model.tool == .filledRectangle, "picking a solid fill picks the filled rectangle tool")
    model.setTool(.rectangle)
    expect(model.style.fill != .solid, "the rectangle tool never holds a solid fill")
    expect(model.annotations.count == beforeFills.count + 3, "each of those drags drew a box")
    model.perform { $0.removeAll { !beforeFills.contains($0.id) } }
    model.setTool(.spotlight)
    drag(canvas, from: CGPoint(x: 496, y: 310), to: CGPoint(x: 612, y: 352))
    expect(model.annotations.last?.tool == .spotlight, "the spotlight tool lights an area")
    let redaction = model.annotations.first { $0.tool == .redact }!.id
    model.selectedID = redaction
    for mode in RedactMode.allCases {
        model.setStyle { $0.redaction = mode }
        let flat = AnnotationRenderer().flatten(base: model.base, scale: model.scale, annotations: model.annotations, outputScale: 1)
        expect(flat != nil, "redaction renders as \(mode.rawValue)")
    }
    model.setStyle { $0.redaction = .blurSecure }
    model.selectedID = nil
    model.setTool(.select)
    drag(canvas, from: CGPoint(x: 40, y: 330), to: CGPoint(x: 120, y: 340))
    expect(model.selectedID == nil && model.annotations.allSatisfy({ $0.tool != .select }), "the select tool draws nothing")

    // Export.
    let flat = AnnotationRenderer().flatten(base: model.base, scale: model.scale, annotations: model.annotations, outputScale: model.scale)
    expect(flat?.width == 1240 && flat?.height == 720, "export keeps full resolution")
    let reduced = AnnotationRenderer().flatten(base: model.base, scale: model.scale, annotations: model.annotations, outputScale: 1)
    expect(reduced?.width == 620 && reduced?.height == 360, "standard-resolution export halves it")

    // Crop mode: a box with handles, held to a shape if asked, applied with Crop.
    let arrowStart = model.annotations[0].endpoints!.from
    model.beginCrop()
    expect(model.crop?.rect == CGRect(x: 0, y: 0, width: 620, height: 360), "crop opens on the whole image")
    model.snapsToEdges = false
    drag(canvas, from: CGPoint(x: 0, y: 0), to: CGPoint(x: 150, y: 44))
    expect(model.crop?.rect == CGRect(x: 150, y: 44, width: 470, height: 316), "dragging a corner handle resizes the box")
    model.snapsToEdges = true
    drag(canvas, from: CGPoint(x: 150, y: 44), to: CGPoint(x: 146, y: 47))
    expect(model.crop?.rect.minX == 150 && model.crop?.rect.minY == 44, "with snapping on, the handle sticks to the sidebar and toolbar edges")
    model.applyCrop()
    settle()
    expect(model.crop == nil && model.size == CGSize(width: 470, height: 316), "Crop resizes the image")
    expect(abs(model.annotations[0].endpoints!.from.x - (arrowStart.x - 150)) < 0.01, "crop moves marks with it")
    model.undo()
    expect(model.size == CGSize(width: 620, height: 360), "undo restores the uncropped image")

    // What the pointer says, and the other ways to shape the box.
    model.beginCrop()
    model.snapsToEdges = false
    expect(canvas.pointer(at: CGPoint(x: 300, y: 180)) == .crosshair, "with nothing cropped, a drag inside draws the box")
    drag(canvas, from: CGPoint(x: 100, y: 100), to: CGPoint(x: 400, y: 300))
    let box = CGRect(x: 100, y: 100, width: 300, height: 200)
    expect(model.crop?.rect == box, "and it does, got \(model.crop?.rect ?? .zero)")
    for (point, wanted, name) in [
        (CGPoint(x: 100, y: 100), .resize(x: -1, y: -1), "top left"), (CGPoint(x: 400, y: 100), .resize(x: 1, y: -1), "top right"),
        (CGPoint(x: 400, y: 300), .resize(x: 1, y: 1), "bottom right"), (CGPoint(x: 100, y: 300), .resize(x: -1, y: 1), "bottom left"),
        (CGPoint(x: 180, y: 101), .resize(x: 0, y: -1), "top side, off its bar"), (CGPoint(x: 399, y: 240), .resize(x: 1, y: 0), "right side"),
        (CGPoint(x: 250, y: 200), .openHand, "middle"), (CGPoint(x: 500, y: 200), .crosshair, "outside"),
    ] as [(CGPoint, CanvasPointer, String)] {
        expect(canvas.pointer(at: point) == wanted, "the crop pointer fits the \(name), got \(canvas.pointer(at: point))")
    }
    expect(canvas.pointer(at: CGPoint(x: 250, y: 200), holdingSpace: true) == .openHand, "Space shows the hand")
    drag(canvas, from: CGPoint(x: 250, y: 200), to: CGPoint(x: 260, y: 200), release: false)
    expect(canvas.pointer(at: CGPoint(x: 260, y: 200)) == .closedHand, "and the hand closes while it drags")
    canvas.mouseUp(with: mouse(.leftMouseUp, canvas, CGPoint(x: 260, y: 200)))
    model.crop?.rect = box
    drag(canvas, from: CGPoint(x: 500, y: 200), to: CGPoint(x: 500, y: 200))
    expect(model.crop?.rect == box, "a click outside leaves the box alone")
    drag(canvas, from: CGPoint(x: 180, y: 100), to: CGPoint(x: 180, y: 60))
    expect(model.crop?.rect == CGRect(x: 100, y: 60, width: 300, height: 240), "a side drags from anywhere along it")
    model.crop?.rect = box
    drag(canvas, from: CGPoint(x: 400, y: 300), to: CGPoint(x: 460, y: 310), flags: .shift)
    expect(model.crop.map { abs($0.rect.width / $0.rect.height - 1.5) < 0.001 && $0.rect.width == 360 } ?? false, "Shift keeps the box's shape")
    model.crop?.rect = box
    drag(canvas, from: CGPoint(x: 400, y: 300), to: CGPoint(x: 420, y: 310), flags: .option)
    expect(model.crop?.rect == CGRect(x: 80, y: 90, width: 340, height: 220), "Option keeps its centre")
    model.crop?.rect = box
    drag(canvas, from: CGPoint(x: 400, y: 200), to: CGPoint(x: 60, y: 200), release: false)
    expect(canvas.pointer(at: CGPoint(x: 60, y: 200)) == .resize(x: -1, y: 0), "the pointer turns over with the box")
    canvas.mouseUp(with: mouse(.leftMouseUp, canvas, CGPoint(x: 60, y: 200)))
    model.crop?.rect = box
    func arrow(_ code: UInt16, _ flags: NSEvent.ModifierFlags = []) {
        canvas.keyDown(with: NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags.union([.numericPad, .function]), timestamp: 0, windowNumber: 0, context: nil,
            characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code
        )!)
    }
    arrow(124); arrow(125, .shift)
    expect(model.crop?.rect.origin == CGPoint(x: 101, y: 110), "arrows nudge the box")
    arrow(123, .option)
    expect(model.crop?.rect == CGRect(x: 101, y: 110, width: 299, height: 200), "and with Option its right side")
    model.cancelCrop()
    model.snapsToEdges = true

    // The same over marks.
    let marksBefore = model.annotations
    model.perform { $0 = [Annotation(kind: .rectangle(CGRect(x: 100, y: 100, width: 200, height: 100)))] }
    model.setTool(.arrow)
    model.selectedID = nil
    expect(canvas.pointer(at: CGPoint(x: 200, y: 150)) == .crosshair, "an empty spot draws")
    expect(canvas.pointer(at: CGPoint(x: 200, y: 100)) == .openHand, "a mark under the pointer moves")
    expect(canvas.pointer(at: CGPoint(x: 200, y: 100), flags: .option) == .copy, "or copies with Option")
    model.selectedID = model.annotations[0].id
    expect(canvas.pointer(at: CGPoint(x: 300, y: 100)) == .resize(x: 1, y: -1), "a selected mark's corner resizes")
    model.selectedID = nil
    model.setTool(.text)
    expect(canvas.pointer(at: CGPoint(x: 500, y: 300)) == .text, "the text tool types")
    model.undo()
    expect(model.annotations == marksBefore, "undo puts the marks back")

    model.beginCrop()
    model.setCropAspect(.square)
    expect(model.crop.map { abs($0.rect.width - $0.rect.height) < 0.01 } ?? false, "a 1:1 ratio squares the box")
    model.setCropPixelSize(width: 400, height: nil)
    expect(model.crop.map { $0.rect.width == 200 && $0.rect.height == 200 } ?? false, "typing a width in pixels keeps the ratio")
    model.cancelCrop()
    expect(model.size == CGSize(width: 620, height: 360), "Cancel leaves the image alone")

    model.rotate(clockwise: true)
    expect(model.size == CGSize(width: 360, height: 620), "rotating turns the image")
    let turned = model.annotations[0].endpoints!.from
    expect(abs(turned.x - (360 - arrowStart.y)) < 0.01 && abs(turned.y - arrowStart.x) < 0.01, "and turns the marks with it")
    model.flip(horizontally: true)
    model.resample(toPixels: CGSize(width: 360, height: 620))
    expect(model.size == CGSize(width: 180, height: 310), "resizing halves the image")
    model.revertToOriginal()
    expect(model.size == CGSize(width: 620, height: 360), "Revert to Original brings the first image back")
    expect(model.annotations[0].endpoints!.from.distance(to: arrowStart) < 0.01, "with every mark where it was drawn")
    expect(!model.canRevert, "and there is nothing more to revert")

    model.beginCrop()
    settle()
    window.displayIfNeeded()
    settle()
    if let frameView = window.contentView?.superview,
       let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) {
        frameView.cacheDisplay(in: frameView.bounds, to: rep)
        if let image = rep.cgImage { write(image, scale: 2, to: path.replacingOccurrences(of: ".png", with: "-crop.png")) }
    }
    model.cancelCrop()
    // The spotlight dims the whole render, so it goes before the window is captured.
    model.perform { $0.removeAll { $0.tool == .spotlight } }
    model.setTool(.arrow)
    model.showToast("Copied")
    settle()

    window.displayIfNeeded()
    settle()
    guard let frameView = window.contentView?.superview,
          let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) else { fatalError("no frame view") }
    frameView.cacheDisplay(in: frameView.bounds, to: rep)
    if let image = rep.cgImage { write(image, scale: 2, to: path) }
    if let flat { write(flat, scale: 2, to: path.replacingOccurrences(of: ".png", with: "-export.png")) }

    // Several marks at once.
    print("several marks")
    model.perform { $0.removeAll() }
    model.setTool(.rectangle)
    drag(canvas, from: CGPoint(x: 60, y: 60), to: CGPoint(x: 140, y: 120), flags: .command)
    drag(canvas, from: CGPoint(x: 250, y: 80), to: CGPoint(x: 300, y: 160), flags: .command)
    drag(canvas, from: CGPoint(x: 420, y: 40), to: CGPoint(x: 520, y: 100), flags: .command)
    let ids = model.annotations.map(\.id)
    model.setTool(.select)
    click(canvas, at: CGPoint(x: 60, y: 90))
    canvas.mouseDown(with: mouse(.leftMouseDown, canvas, CGPoint(x: 250, y: 120), flags: .shift))
    canvas.mouseUp(with: mouse(.leftMouseUp, canvas, CGPoint(x: 250, y: 120), flags: .shift))
    expect(model.selectedIDs == Set(ids.prefix(2)), "shift-click adds a second mark to the selection")
    drag(canvas, from: CGPoint(x: 60, y: 90), to: CGPoint(x: 80, y: 90), flags: .command)
    expect(model.annotations[0].frame.minX == 80 && model.annotations[1].frame.minX == 270 && model.annotations[2].frame.minX == 420,
           "dragging one of them moves both, and only them")
    model.undo()
    model.select(Array(ids.prefix(2)))
    model.setColor(.blue)
    expect(model.annotations[0].color == .blue && model.annotations[1].color == .blue && model.annotations[2].color != .blue,
           "a colour applies to every selected mark")
    model.undo()
    model.selectedID = nil
    drag(canvas, from: CGPoint(x: 40, y: 20), to: CGPoint(x: 320, y: 200))
    expect(model.selectedIDs == Set(ids.prefix(2)), "a selection box picks up the marks it touches")
    canvas.selectAll(nil)
    expect(model.selectedIDs == Set(ids), "Select All selects every mark")
    model.distribute(horizontally: true)
    let gaps = zip(model.annotations, model.annotations.dropFirst()).map { $1.frame.minX - $0.frame.maxX }
    expect(gaps.count == 2 && abs(gaps[0] - gaps[1]) < 0.01, "Distribute Horizontally evens out the gaps")
    model.align(.top)
    expect(Set(model.annotations.map(\.frame.minY)).count == 1, "Align Top lines their tops up")
    model.undo(); model.undo()
    expect(model.annotations.map(\.frame.minX) == [60, 250, 420], "and undo takes both back")
    model.selectedID = ids[0]
    model.align(.centerX)
    expect(abs(model.annotations[0].frame.midX - 310) < 0.01, "one mark aligns to the middle of the image")
    model.undo()
    model.selectedID = ids[0]
    model.arrange(.front)
    expect(model.annotations.last?.id == ids[0], "Bring to Front puts it on top")
    model.arrange(.backward)
    expect(model.annotations[1].id == ids[0], "Send Backward takes it down one")
    model.arrange(.back)
    expect(model.annotations.first?.id == ids[0], "Send to Back puts it at the bottom")
    canvas.selectAll(nil)
    canvas.delete(nil)
    expect(model.annotations.isEmpty, "Delete removes every selected mark")
    model.undo()

    // Snapping a move to another mark's edge, or the image's centre.
    model.selectedID = nil
    func frame(_ id: UUID) -> CGRect { model.annotations.first { $0.id == id }!.frame }
    drag(canvas, from: CGPoint(x: 250, y: 120), to: CGPoint(x: 367, y: 120))
    expect(abs(frame(ids[1]).maxX - 420) < 0.01, "a moved mark's edge snaps to the next mark's edge")
    drag(canvas, from: CGPoint(x: 370, y: 120), to: CGPoint(x: 372, y: 120), flags: .command)
    expect(abs(frame(ids[1]).minX - 372) < 0.01, "holding ⌘ moves it freely")
    drag(canvas, from: CGPoint(x: 372, y: 120), to: CGPoint(x: 287, y: 120))
    expect(abs(frame(ids[1]).midX - 310) < 0.01, "and its centre snaps to the image's centre")

    // Renders mid-drag: a move lined up with the image's centre, and a shape's size as it's drawn.
    func snapshot(_ suffix: String) {
        settle()
        window.displayIfNeeded()
        if let frameView = window.contentView?.superview,
           let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) {
            frameView.cacheDisplay(in: frameView.bounds, to: rep)
            if let image = rep.cgImage { write(image, scale: 2, to: path.replacingOccurrences(of: ".png", with: "-\(suffix).png")) }
        }
    }
    let middle = frame(ids[1])
    drag(canvas, from: CGPoint(x: middle.minX, y: 120), to: CGPoint(x: middle.minX + 1, y: 121), release: false)
    snapshot("guides")
    canvas.mouseUp(with: mouse(.leftMouseUp, canvas, CGPoint(x: middle.minX + 1, y: 121)))
    model.setTool(.rectangle)
    drag(canvas, from: CGPoint(x: 80, y: 200), to: CGPoint(x: 230, y: 300), flags: .command, release: false)
    snapshot("measure")
    canvas.mouseUp(with: mouse(.leftMouseUp, canvas, CGPoint(x: 230, y: 300)))
    model.undo()
    model.setTool(.select)
    canvas.selectAll(nil)
    snapshot("selected")
    model.selectedID = nil

    // Copying marks out and pasting them back.
    let clipboard = NSPasteboard(name: NSPasteboard.Name("shotput-dev.marks"))
    clipboard.clearContents()
    clipboard.setData(Data([0]), forType: .png)
    model.selectedID = ids[0]
    canvas.addSelectedMarks(to: clipboard)
    let copied = clipboard.data(forType: CanvasView.marksType).flatMap { try? JSONDecoder().decode([Annotation].self, from: $0) }
    expect(copied?.count == 1 && clipboard.data(forType: .png) != nil, "⌘C puts the selected mark on the clipboard beside the image")
    if let copied {
        model.paste(copied)
        expect(model.annotations.count == 4 && model.selected?.frame.minX == copied[0].frame.minX + 12,
               "pasting where the mark already is steps the copy aside")
        model.paste(copied)
        expect(model.selected?.frame.minX == copied[0].frame.minX + 24, "and the next paste steps further")
    }
    clipboard.releaseGlobally()

    // Recent colours and text alignment.
    model.setColor(Ink(hex: 0x123456))
    model.setColor(Ink(hex: 0x654321), coalesce: "picker")
    model.setColor(Ink(hex: 0x765432), coalesce: "picker")
    model.setColor(.red)
    expect(model.recentColors.prefix(2) == [Ink(hex: 0x765432), Ink(hex: 0x123456)],
           "custom colours are kept, and a drag through the picker counts once")
    var centred = MarkStyle.defaults(for: .text)
    centred.alignment = .center
    let attributes = TextMetrics.attributes(centred)
    expect((attributes[.paragraphStyle] as? NSParagraphStyle)?.alignment == .center, "centred text is laid out centred")
    model.selectedID = nil

    // Text wrapping.
    print("text wrapping")
    model.perform { $0.removeAll() }
    let magnification = canvas.enclosingScrollView?.magnification ?? 1
    model.setTool(.text)
    canvas.mouseDown(with: mouse(.leftMouseDown, canvas, CGPoint(x: 420, y: 40)))
    canvas.subviews.compactMap { $0 as? NSTextView }.first?.string = "A label long enough to reach the edge of the screenshot"
    canvas.commitText()
    let wrapped = model.annotations.last
    let oneLine = TextMetrics.textSize("A", model.style(for: .text)).height
    expect(wrapped?.wrapWidth != nil && (wrapped?.frame.maxX ?? .infinity) <= 621, "text typed near the right edge wraps to stay on the image")
    expect((wrapped?.frame.height ?? 0) > oneLine * 1.8, "onto more than one line")
    canvas.mouseDown(with: mouse(.leftMouseDown, canvas, CGPoint(x: 60, y: 220)))
    canvas.subviews.compactMap { $0 as? NSTextView }.first?.string = "Short"
    canvas.commitText()
    expect(model.annotations.last?.wrapWidth == nil, "short text keeps no wrap width")
    if let wrapped {
        model.selectedID = wrapped.id
        let handle = CGPoint(x: wrapped.frame.maxX + 4 / magnification, y: wrapped.frame.midY)
        drag(canvas, from: handle, to: handle - CGPoint(x: 60, y: 0))
        let narrower = model.annotations.first { $0.id == wrapped.id }
        expect((narrower?.wrapWidth ?? .infinity) < wrapped.wrapWidth! - 50, "dragging the right-edge handle narrows the wrap")
        expect((narrower?.frame.height ?? 0) > wrapped.frame.height, "and the text grows taller to fit")
        if let narrower {
            let point = CGPoint(x: narrower.frame.maxX + 4 / magnification, y: narrower.frame.midY)
            click(canvas, at: point, clicks: 2)
            expect(model.annotations.first { $0.id == wrapped.id }?.wrapWidth == nil, "double clicking the handle unwraps it")
        }
        model.undo()
    }

    // Drawing past the edge of the screenshot.
    print("drawing past the edge")
    model.perform { $0.removeAll() }
    model.selectedID = nil
    model.setTool(.rectangle)
    drag(canvas, from: CGPoint(x: 0, y: 0), to: CGPoint(x: 620, y: 360))
    expect(model.canvas == model.imageBounds, "a box around the whole image adds no transparent border")
    model.perform { $0.removeAll() }
    drag(canvas, from: CGPoint(x: 540, y: 280), to: CGPoint(x: 690, y: 410))
    expect(model.canvas.maxX > 690 && model.canvas.maxY > 410, "a rectangle drawn past the corner grows the canvas")
    let extended = AnnotationRenderer().flatten(base: model.base, scale: 2, annotations: model.annotations, outputScale: 2)
    expect((extended?.width ?? 0) > 1240 && (extended?.height ?? 0) > 720, "and the export takes it in")
    expect(extended.map { alpha(of: $0, x: $0.width - 3, y: 3) == 0 } ?? false, "transparent where there's no screenshot")
    expect(extended.map { alpha(of: $0, x: 20, y: 20) == 255 } ?? false, "with the screenshot itself still opaque")
    if let clip = canvas.superview {
        model.setTool(.arrow)
        drag(clip, from: CGPoint(x: -24, y: 120), to: CGPoint(x: 90, y: 120))
        expect(model.annotations.last?.endpoints?.from.x == -24, "dragging in the space beside the image draws there")
        expect(model.canvas.minX < -24, "and grows the canvas to the left")
    }
    model.setTool(.redact)
    drag(canvas, from: CGPoint(x: -10, y: 300), to: CGPoint(x: 40, y: 340))
    expect(model.annotations.last?.frame.minX == -10, "a redaction can cover marks past the edge")
    model.perform { $0.removeAll() }
    drag(canvas, from: CGPoint(x: -10, y: 300), to: CGPoint(x: 40, y: 340))
    expect(model.annotations.last?.frame.minX == 0, "with nothing out there, it starts on the image")
    model.selectedID = nil
    settle()
    window.displayIfNeeded()
    settle()
    if let frameView = window.contentView?.superview,
       let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) {
        frameView.cacheDisplay(in: frameView.bounds, to: rep)
        if let image = rep.cgImage { write(image, scale: 2, to: path.replacingOccurrences(of: ".png", with: "-past-edge.png")) }
    }
    if let extended = AnnotationRenderer().flatten(base: model.base, scale: 2, annotations: model.annotations, outputScale: 2) {
        write(extended, scale: 2, to: path.replacingOccurrences(of: ".png", with: "-past-edge-export.png"))
    }
    model.beginCrop()
    model.crop?.rect = CGRect(x: 0, y: 0, width: 600, height: 340)
    model.applyCrop()
    expect(model.canvas == model.imageBounds, "a crop cuts what reached past the edge instead of growing back")
    model.undo()
    model.setTool(.arrow)
    drawingChecks(expect, render: path.replacingOccurrences(of: ".png", with: "-curves.png"))
    print(failures == 0 ? "all checks passed" : "\(failures) check(s) failed")
    // So CI sees it.
    if failures > 0 { exit(1) }
}

// MARK: Selection overlay

@MainActor
func overlayHarness(to path: String) {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    guard let screen = NSScreen.main else { fatalError("no screen") }
    let size = screen.frame.size
    let scale: CGFloat = 2

    // Front window first, as the window server reports them.
    let front = CGRect(x: 200, y: 200, width: 600, height: 400)
    let back = CGRect(x: 500, y: 300, width: 700, height: 450)
    let still = bitmap(width: Int(size.width * scale), height: Int(size.height * scale)) { ctx in
        ctx.scaleBy(x: scale, y: scale)
        ctx.setFillColor(rgb(0x4A8FB0))
        ctx.fill(CGRect(origin: .zero, size: size))
        for (rect, hex) in [(back, 0xFBFBF9), (front, 0x222220)] {
            ctx.setFillColor(rgb(UInt(hex)))
            ctx.addPath(CGPath(roundedRect: rect, cornerWidth: 10, cornerHeight: 10, transform: nil))
            ctx.fillPath()
            ctx.setFillColor(rgb(0xE5484D))
            ctx.fillEllipse(in: CGRect(x: rect.minX + 14, y: rect.maxY - 24, width: 12, height: 12))
        }
    }
    let shot = DisplayShot(screen: screen, image: still, scale: scale)
    let windows = [WindowInfo(id: 1, frame: front), WindowInfo(id: 2, frame: back)]
    let visible = CGRect(x: 0, y: 0, width: size.width, height: size.height - 30)

    let overlay = SelectionOverlay(mode: .area)
    var outcome: SelectionOverlay.Outcome?
    overlay.completion = { outcome = $0 }
    let view = OverlayView(overlay: overlay, shot: shot, windows: windows, visibleFrame: visible, showHint: true)
    let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: true)
    window.contentView = view

    func render(_ suffix: String) {
        guard let layer = view.layer else { return }
        let image = bitmap(width: Int(size.width), height: Int(size.height)) { layer.render(in: $0) }
        write(image, scale: 1, to: path.replacingOccurrences(of: ".png", with: "-\(suffix).png"))
    }

    print("overlay")
    view.pointerMoved(to: CGPoint(x: 204, y: 420))
    expect(view.pointer == CGPoint(x: 200, y: 420), "pointer snaps to a visible window edge")
    view.pointerMoved(to: CGPoint(x: 204, y: 420), snapping: false)
    expect(view.pointer == CGPoint(x: 204, y: 420), "holding command turns snapping off")
    view.pointerMoved(to: CGPoint(x: 503, y: 450))
    expect(view.pointer.x == 503, "an edge hidden behind another window does not snap")
    view.pointerMoved(to: CGPoint(x: 503, y: 700))
    expect(view.pointer.x == 500, "the same edge snaps where it is visible")
    view.pointerMoved(to: CGPoint(x: 900, y: size.height - 33))
    expect(view.pointer.y == size.height - 30, "pointer snaps to the menu bar edge")
    view.pointerMoved(to: CGPoint(x: 203, y: 597))
    expect(view.pointer == CGPoint(x: 200, y: 600), "pointer snaps to a window corner")
    render("hover")

    drag(view, from: CGPoint(x: 203, y: 597), to: CGPoint(x: 640, y: 330), release: false)
    render("drag")
    view.mouseUp(with: mouse(.leftMouseUp, view, CGPoint(x: 640, y: 330)))
    if case let .area(rect, _)? = outcome {
        expect(rect == CGRect(x: 200, y: 330, width: 440, height: 270), "selection reports the snapped rect, got \(rect)")
        let crop = shot.crop(rect)
        expect(crop?.width == 880 && crop?.height == 540, "crop is pixel exact at 2x")
        if let crop {
            write(crop, scale: 2, to: path.replacingOccurrences(of: ".png", with: "-crop.png"))
        }
    } else {
        expect(false, "releasing the drag finishes with an area")
    }

    // Window mode.
    let picker = SelectionOverlay(mode: .window)
    var picked: SelectionOverlay.Outcome?
    picker.completion = { picked = $0 }
    let pickerView = OverlayView(overlay: picker, shot: shot, windows: windows, visibleFrame: visible, showHint: false)
    let pickerWindow = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: true)
    pickerWindow.contentView = pickerView
    pickerView.pointerMoved(to: CGPoint(x: 700, y: 500))
    if let layer = pickerView.layer {
        let image = bitmap(width: Int(size.width), height: Int(size.height)) { layer.render(in: $0) }
        write(image, scale: 1, to: path.replacingOccurrences(of: ".png", with: "-window.png"))
    }
    pickerView.mouseUp(with: mouse(.leftMouseUp, pickerView, CGPoint(x: 700, y: 500)))
    expect(picked == nil, "a release with no press of its own captures nothing")
    click(pickerView, at: CGPoint(x: 700, y: 500))
    if case let .window(info, _)? = picked {
        expect(info.id == 1, "window mode picks the frontmost window under the pointer")
    } else {
        expect(false, "clicking in window mode picks a window")
    }

    // Switching modes.
    func press(_ view: NSView, _ code: UInt16, _ flags: NSEvent.ModifierFlags = []) {
        view.keyDown(with: NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
            characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code
        )!)
    }
    let modes = SelectionOverlay(mode: .area)
    var chosen: SelectionOverlay.Outcome?
    modes.completion = { chosen = $0 }
    let modesView = OverlayView(overlay: modes, shot: shot, windows: windows, visibleFrame: visible, showHint: false)
    let modesWindow = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: true)
    modesWindow.contentView = modesView
    modesView.pointerMoved(to: CGPoint(x: 700, y: 500))
    press(modesView, 48)
    expect(modes.mode == .window, "Tab goes from area to window")
    press(modesView, 48)
    expect(modes.mode == .screen, "then to screen")
    press(modesView, 48)
    expect(modes.mode == .area, "and round to area")
    press(modesView, 48, .shift)
    expect(modes.mode == .screen, "Shift-Tab goes back")
    press(modesView, 49)
    expect(modes.mode == .window, "Space picks windows")
    press(modesView, 49)
    expect(modes.mode == .area, "and Space again an area")
    press(modesView, 20)
    expect(modes.mode == .screen, "3 is the screen")
    modesView.modeDidChange()
    modesView.pointerMoved(to: CGPoint(x: 700, y: 500))
    if let layer = modesView.layer {
        let image = bitmap(width: Int(size.width), height: Int(size.height)) { layer.render(in: $0) }
        write(image, scale: 1, to: path.replacingOccurrences(of: ".png", with: "-screen.png"))
    }
    // The bar sits in the middle at the foot of the display: area, window, screen.
    click(modesView, at: CGPoint(x: size.width / 2, y: 48))
    expect(modes.mode == .window && chosen == nil, "clicking the mode bar switches mode and captures nothing")
    modesView.modeDidChange()
    press(modesView, 18)
    modesView.modeDidChange()
    modesView.pointerMoved(to: CGPoint(x: 701, y: 501), snapping: false)
    press(modesView, 124)
    press(modesView, 126, .shift)
    expect(modesView.pointer == CGPoint(x: 702, y: 511), "arrow keys move the crosshair by one, ten with Shift")
    modesView.pointerMoved(to: CGPoint(x: 220, y: 582), snapping: false)
    expect(modesView.colorUnderPointer == Ink(hex: 0xE5484D), "reads the colour under the pointer, got \(modesView.colorUnderPointer?.hexString ?? "none")")
    let began = Date()
    for i in 0 ..< 500 { modesView.pointerMoved(to: CGPoint(x: 300 + i, y: 400)) }
    print(String(format: "        %.3f ms per pointer move", Date().timeIntervalSince(began) * 2))
    press(modesView, 8)
    if case .color? = chosen { expect(true, "C copies the colour") } else { expect(false, "C copies the colour") }
    modes.completion = { chosen = $0 }
    press(modesView, 20)
    modesView.modeDidChange()
    press(modesView, 36)
    if case .screen? = chosen { expect(true, "Return captures the screen") } else { expect(false, "Return captures the screen") }
    // Shapes held with R.
    let shapes = SelectionOverlay(mode: .area)
    var shaped: SelectionOverlay.Outcome?
    shapes.completion = { shaped = $0 }
    let shapesView = OverlayView(overlay: shapes, shot: shot, windows: [], visibleFrame: visible, showHint: false)
    let shapesWindow = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: true)
    shapesWindow.contentView = shapesView
    shapesView.pointerMoved(to: CGPoint(x: 300, y: 700))
    for _ in 0 ..< 3 { press(shapesView, 15) }
    expect(OverlayView.ratio == .wide, "R goes round the shapes")
    drag(shapesView, from: CGPoint(x: 300, y: 700), to: CGPoint(x: 620, y: 690), release: false)
    if let layer = shapesView.layer {
        write(bitmap(width: Int(size.width), height: Int(size.height)) { layer.render(in: $0) }, scale: 1, to: path.replacingOccurrences(of: ".png", with: "-ratio.png"))
    }
    shapesView.mouseUp(with: mouse(.leftMouseUp, shapesView, CGPoint(x: 620, y: 690)))
    if case let .area(rect, _)? = shaped {
        expect(rect == CGRect(x: 300, y: 520, width: 320, height: 180), "the selection keeps 16:9, got \(rect)")
    } else {
        expect(false, "a held shape captures an area")
    }
    shaped = nil
    shapes.completion = { shaped = $0 }
    drag(shapesView, from: CGPoint(x: 60, y: 40), to: CGPoint(x: 0, y: 0))
    if case let .area(rect, _)? = shaped {
        expect(shapesView.bounds.contains(rect) && rect.size == CGSize(width: 60, height: 34), "and stays on the display, got \(rect)")
    } else {
        expect(false, "a held shape captures in a corner")
    }
    OverlayView.ratio = .free

    // Codes.
    func code(_ text: String, side: CGFloat, on canvas: CGFloat) -> CGImage {
        let filter = CIFilter(name: "CIQRCodeGenerator")!
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        let output = filter.outputImage!
        let qr = CIContext().createCGImage(output, from: output.extent)!
        return bitmap(width: Int(canvas), height: Int(canvas)) { ctx in
            ctx.setFillColor(rgb(0xFFFFFF))
            ctx.fill(CGRect(x: 0, y: 0, width: canvas, height: canvas))
            ctx.interpolationQuality = .none
            ctx.draw(qr, in: CGRect(x: 40, y: 40, width: side, height: side))
        }
    }
    let link = "https://example.com/a?b=c"
    expect(CodeReader.payload(in: code(link, side: 300, on: 400)) == link, "reads a QR code")
    expect(CodeReader.payload(in: code(link, side: 200, on: 1200)) == nil, "leaves a small code on a page to the text")

    let count = CountdownModel(total: 5)
    count.left = 3
    let countView = NSHostingView(rootView: CountdownView(model: count, outline: CGRect(x: 4, y: 4, width: 400, height: 240)))
    countView.frame = CGRect(x: 0, y: 0, width: 408, height: 248)
    countView.layoutSubtreeIfNeeded()
    if let rep = countView.bitmapImageRepForCachingDisplay(in: countView.bounds) {
        countView.cacheDisplay(in: countView.bounds, to: rep)
        if let image = rep.cgImage { write(image, scale: 2, to: path.replacingOccurrences(of: ".png", with: "-timer.png")) }
    }
    print(failures == 0 ? "all checks passed" : "\(failures) check(s) failed")
    // So CI sees it.
    if failures > 0 { exit(1) }
}
