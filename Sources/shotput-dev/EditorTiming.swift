import AppKit
@testable import ShotputKit

/// shotput-dev editor-timing -   Offscreen, using a private pasteboard.
@MainActor
func editorTiming() {
    NSApplication.shared.setActivationPolicy(.prohibited)
    func time(_ label: String, count: Int = 1, _ body: (Int) -> Void) {
        var samples: [Double] = []
        for i in 0 ..< count {
            let start = CACurrentMediaTime()
            autoreleasepool { body(i) }
            samples.append((CACurrentMediaTime() - start) * 1000)
        }
        print(String(format: "%@: %.2f ms", label, samples.sorted()[count / 2]))
    }

    for width in [5120, 6016] {
        let height = width * 9 / 16
        print("\(width) × \(height), median per operation")
        let base = bitmap(width: width, height: height) { ctx in
            ctx.setFillColor(rgb(0xfafafa))
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            ctx.setFillColor(rgb(0x343444))
            for y in stride(from: 100, to: height, by: 40) {
                ctx.fill(CGRect(x: 300, y: y, width: 800 + y % 600, height: 10))
            }
        }
        let capture = Capture(image: base, scale: 2)
        var editor: EditorWindowController!
        time("init only", count: 3) { _ in
            editor = EditorWindowController(capture: capture)
        }
        time("init + layout", count: 3) { _ in
            editor = EditorWindowController(capture: capture)
            editor.layOut()
        }
        let canvas = editor.canvas
        let model = editor.model
        func mouse(_ type: NSEvent.EventType, _ point: CGPoint) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: canvas.convert(point, to: nil), modifierFlags: [],
                               timestamp: 0, windowNumber: editor.window!.windowNumber, context: nil,
                               eventNumber: 0, clickCount: 1, pressure: 1)!
        }

        time("edge detection", count: 3) { _ in _ = EdgeFinder.edges(in: base, scale: 2) }
        model.snapsToEdges = true
        model.beginCrop()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        canvas.mouseDown(with: mouse(.leftMouseDown, .zero))
        time("first crop drag") { _ in
            canvas.mouseDragged(with: mouse(.leftMouseDragged, CGPoint(x: 150, y: 120)))
        }
        canvas.mouseUp(with: mouse(.leftMouseUp, CGPoint(x: 150, y: 120)))
        model.cancelCrop()

        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 2, y: -2)
        let renderer = AnnotationRenderer()
        var marks: [Annotation] = []
        for i in 0 ..< 8 {
            let y = CGFloat(i * 90 + 80)
            marks.append(Annotation(kind: .rectangle(CGRect(x: 200, y: y, width: 300, height: 54))))
            marks.append(Annotation(kind: .highlight([CGPoint(x: 600, y: y), CGPoint(x: 950, y: y)])))
        }
        let points = (0 ..< 1000).map { CGPoint(x: 100 + CGFloat($0) * 2, y: 880 + 40 * sin(CGFloat($0) / 30)) }
        marks.append(Annotation(kind: .pen(points)))
        model.perform { $0 = marks }
        model.setTool(.pen)
        canvas.mouseDown(with: mouse(.leftMouseDown, CGPoint(x: 200, y: 1100)))
        // Inspect the highlighter layer before AppKit has a chance to display it.
        let marker = canvas.subviews.suffix(2).first!
        var redraws = 0
        func flushChanges() {
            var flushed = false
            DispatchQueue.main.async {
                if marker.needsDisplay || marker.layer?.needsDisplay() == true { redraws += 1 }
                flushed = true
            }
            while !flushed { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        }
        flushChanges()
        redraws = 0
        time("pen drag + sync", count: 30) { i in
            marker.needsDisplay = false
            canvas.mouseDragged(with: mouse(.leftMouseDragged, CGPoint(x: 210 + i * 10, y: 1100)))
            flushChanges()
        }
        print("marker invalidations during 30 pen events: \(redraws)")
        canvas.mouseUp(with: mouse(.leftMouseUp, CGPoint(x: 500, y: 1100)))
        time("marks at 2x", count: 5) { _ in
            renderer.draw(marks, base: base, scale: 2, zoom: 1, in: ctx, pass: .marks)
        }
        time("markers at 2x", count: 5) { _ in
            renderer.draw(marks, base: base, scale: 2, zoom: 1, in: ctx, pass: .markers)
        }
        let labels = [
            Annotation(kind: .text(origin: CGPoint(x: 180, y: 320), string: "Check this label")),
            Annotation(kind: .counter(center: CGPoint(x: 600, y: 320), number: 1)),
        ]
        time("label + counter at 2x", count: 5) { _ in
            renderer.draw(labels, base: base, scale: 2, zoom: 1, in: ctx, pass: .marks)
        }
        for mode in [RedactMode.pixelate, .blurSecure, .blurSmooth] {
            var mark = Annotation(kind: .redact(CGRect(x: 100, y: 100, width: 700, height: 300)))
            mark.style.redaction = mode
            time("moving \(mode)", count: 7) { _ in
                mark = mark.translated(by: CGPoint(x: 5, y: 2))
                renderer.draw([mark], base: base, scale: 2, zoom: 1, in: ctx, pass: .marks)
            }
        }
        var image: CGImage!
        time("flatten", count: 3) { _ in
            image = AnnotationRenderer().flatten(base: base, scale: 2, annotations: marks, outputScale: 2)!
        }
        time("PNG", count: 3) { _ in _ = ImageCoding.pngData(image, scale: 2) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        model.perform { $0 = marks }
        model.selectedID = marks.first!.id
        let expected = Output.encode(image, scale: 2)!.data
        time("Copy until return") { _ in editor.copyImage(to: board, done: false) }
        let data = board.data(forType: CanvasView.marksType)!
        let selection = try! JSONDecoder().decode([Annotation].self, from: data)
        precondition(selection == [marks[0]], "Wrong marks")
        precondition(board.data(forType: .png) == expected, "Immediate paste failed")
        editor.copyImage(to: board, done: false)
        board.clearContents()
        board.setString("newer", forType: .string)
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        precondition(board.string(forType: .string) == "newer" && board.data(forType: .png) == nil)
        time("Done until return") { _ in editor.copyImage(to: board, done: true) }
        precondition(CFEqual(capture.image.dataProvider!.data!, image.dataProvider!.data!), "Wrong capture")
        precondition(board.data(forType: CanvasView.marksType) == nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        precondition(board.data(forType: .png) == expected, "Done paste failed")
        print("pasteboard checks passed")
    }
}
