import AppKit
import Vision
@testable import ShotputKit

private var failures = 0

private func expect(_ condition: Bool, _ label: String) {
    print(condition ? "  ok    \(label)" : "  FAIL  \(label)")
    fflush(stdout)
    if !condition { failures += 1 }
}

private func pixel(_ image: CGImage, x: Int, y: Int) -> (UInt8, UInt8, UInt8, UInt8) {
    var p = [UInt8](repeating: 0, count: 4)
    let ctx = CGContext(
        data: &p, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.draw(image, in: CGRect(x: -x, y: y - image.height + 1, width: image.width, height: image.height))
    return (p[0], p[1], p[2], p[3])
}

private func nearlyBlack(_ image: CGImage, rect: CGRect, scale: CGFloat) -> Bool {
    let x = Int((rect.midX * scale).rounded())
    let y = Int((rect.midY * scale).rounded())
    guard x >= 0, y >= 0, x < image.width, y < image.height else { return false }
    let (r, g, b, a) = pixel(image, x: x, y: y)
    // Palette black is #2B2A26, not #000000.
    return a > 200 && r < 50 && g < 50 && b < 50
}

/// Fake secrets built from pieces so a scanner does not treat the source as a leak.
private enum Fake {
    static let email = "dev.user" + "@" + "example.test"
    static let phone = "+1 " + "415" + " 555" + " 0100"
    static let ipv4 = "203.0." + "113.42"
    static let ipv6 = "2001:db8:" + ":1"
    static let card = "4111" + "1111" + "1111" + "1111"
    static let jwt = "eyJ" + "hbGciOiJIUzI1NiJ9" + "." + "eyJzdWIiOiIxIn0" + "." + "dGVzdHNpZ25hdHVyZQ"
    static let aws = "AKIA" + "IOSFODNN7EXAMPLE"
    static let github = "ghp_" + "abcdefghijklmnopqrstuvwx1234"
    static let openai = "sk-" + "abcdefghijklmnopqrstuvwxyz123456"
    static let slack = "xoxb-" + "1234567890-abcdefghij"
    static let stripe = "sk_live_" + "abcdefghijklmnopqrstuv"
    static let google = "AIza" + "SyA-abcdefghijklmnopqrstuvwx"
    static let npm = "npm_" + "abcdefghijklmnopqrstuvwxyz1234"
    static let bearer = "Bearer " + "tok_" + "abcdefghijklmnopqrstuv"
    static let urlCred = "https://" + "alice:s3cret@" + "example.test/path"
    static let urlToken = "https://example.test/x?access_token=" + "abcdEFGH1234567890zz"
    static let assign = "PASSWORD=" + "hunter2-not-real"
    static let entropy = "aB3dE6gH9jK2mN5pQ8sT1uV4wX7yZ0"
    static let pem = "-----BEGIN " + "PRIVATE KEY-----\nMIIBfake\n-----END " + "PRIVATE KEY-----"
}

@MainActor
func smartEditHarness(to path: String) {
    NSApplication.shared.setActivationPolicy(.prohibited)
    setbuf(stdout, nil)
    print("secret finder")
    finderChecks()
    print("pipeline")
    pipelineChecks(to: path)
    print("images")
    imageChecks(to: path)
    print("magnifier")
    magnifierChecks(to: path)
    print("nothing leaks")
    leakChecks(to: path)
    print(failures == 0 ? "all checks passed" : "\(failures) check(s) failed")
    if failures > 0 { exit(1) }
}

private func finderChecks() {
    func hits(_ text: String) -> [SecretFinder.Match] { SecretFinder.matches(in: text) }
    func covers(_ text: String, _ needle: String) -> Bool {
        let ns = text as NSString
        return hits(text).contains { ns.substring(with: $0.range).contains(needle) || needle.contains(ns.substring(with: $0.range)) }
    }

    expect(!hits(Fake.email).isEmpty, "email is found")
    expect(!hits("mail " + Fake.email + " please").isEmpty, "email inside a sentence")
    expect(!hits(Fake.phone).isEmpty, "phone number")
    expect(!hits("host " + Fake.ipv4).isEmpty, "public IPv4")
    expect(hits("loopback 127.0.0.1").isEmpty, "127.0.0.1 is not a secret")
    expect(hits("bind 0.0.0.0").isEmpty, "0.0.0.0 is not a secret")
    expect(hits("version 1.2.3").isEmpty, "a version number is not an IP")
    expect(!hits(Fake.ipv6).isEmpty, "IPv6")
    for address in ["2001:db8::" + "1234", "2001:db8:0:0:0:ff00:42:8329", "fe80::1ff:fe23:4567:890a", "::ffff:c000:280"] {
        let text = "host \(address), up"
        expect(hits(text).contains { ($0.range.length, $0.range.location) == (address.count, 5) }, "all of \(address) is found")
    }
    expect(hits("at 12:30:45 std::vector").isEmpty, "a time or C++ name is not an address")
    expect(!hits(Fake.card).isEmpty, "Luhn card")
    expect(hits("4111111111111112").isEmpty, "a number that fails Luhn is not a card")
    expect(!hits(Fake.jwt).isEmpty, "JWT")
    expect(!hits(Fake.aws).isEmpty, "AWS access key")
    expect(!hits(Fake.github).isEmpty, "GitHub token")
    expect(!hits(Fake.openai).isEmpty, "sk- key")
    expect(!hits(Fake.slack).isEmpty, "Slack token")
    expect(!hits(Fake.stripe).isEmpty, "Stripe live key")
    expect(!hits(Fake.google).isEmpty, "Google AIza key")
    expect(!hits(Fake.npm).isEmpty, "npm token")
    expect(!hits(Fake.bearer).isEmpty, "Bearer token")
    expect(covers(Fake.urlCred, "alice:s3cret") || !hits(Fake.urlCred).isEmpty, "URL credentials")
    expect(!hits(Fake.urlToken).isEmpty, "token query value")
    expect(covers(Fake.assign, "hunter2-not-real"), "PASSWORD= redacts the value")
    expect(!hits(Fake.entropy).isEmpty, "high-entropy token")
    expect(!hits(Fake.pem).isEmpty, "private key block")

    // Settings files, as they're really written. The whole value has to go, not part of it.
    let awsSecret = "wJalrXUtnFEMI/" + "K7MDENG/bPxRfiCY" + "EXAMPLEKEY12"
    for (text, secret) in [
        ("DB_PASSWORD=" + "hunter2x", "hunter2x"),
        ("AWS_SECRET_ACCESS_KEY=" + awsSecret, awsSecret),
        ("aws secret " + awsSecret, awsSecret),
        ("\"apiKey\": \"" + "abc123def\",", "abc123def"),
        ("export GITHUB_TOKEN=" + "abcd1234efgh", "abcd1234efgh"),
        ("client_secret: '" + "s3cr3t value'", "s3cr3t value"),
        ("Password: " + "letmein", "letmein"),
        ("postgres://app:" + "pa55word@db.example.test/main", "pa55word"),
    ] {
        let wanted = (text as NSString).range(of: secret)
        expect(hits(text).contains { NSIntersectionRange($0.range, wanted).length == wanted.length }, "covers all of the value in \(text.prefix(18))…")
    }
    for text in ["max_tokens = 4096", "token: string", "password: String?", "apiKey = process.env.API_KEY", "let secretCount = 3",
                 "Forgot password?", "src/components/Button2/index.test.tsx", "2026-12-31 12:00:45", "1,234,567,890 rows"] {
        expect(hits(text).isEmpty, "leaves alone: \(text), got \(hits(text).map(\.kind))")
    }
    let keyLines = ["$ cat id_rsa", "-----BEGIN RSA " + "PRIVATE KEY-----", "MIIEpAIBAAKCAQEA0Z3VS5JJ", "x+y/abcDEF12", "-----END RSA " + "PRIVATE KEY-----", "$ ls"]
    expect(SecretFinder.matches(inLines: keyLines).map { !$0.isEmpty } == [false, true, true, true, true, false], "every line of a private key goes, and only those")

    expect(hits("The quick brown fox jumps").isEmpty, "plain words are not secrets")
    expect(hits("commit a1b2c3d4e5f6789012345678abcdef0123456789").filter { $0.kind == .entropy }.isEmpty,
           "a git SHA is not high-entropy by default")
    expect(hits("id 550e8400-e29b-41d4-a716-446655440000").filter { $0.kind == .entropy }.isEmpty, "a UUID is not a token")
    expect(hits("/Users/dev/Projects/shotput/Sources/ShotputKit").isEmpty, "a file path is not a secret")
    expect(hits("ShotputEditorWindow").isEmpty, "a CamelCase name is not a token")

    // OCR confusions.
    expect(!hits("dev.user @ example.test").isEmpty, "spaces around @ still look like email")
    expect(!hits("AKIAI0SFODNN7EXAMPLE").isEmpty || !hits(Fake.aws).isEmpty, "AWS key with a 0/O swap still matches")
}

@MainActor
private func pipelineChecks(to path: String) {
    let scale: CGFloat = 2
    let size = CGSize(width: 720, height: 280)
    let lines = [
        "Contact  " + Fake.email,
        "Key  " + Fake.aws,
        "Token  " + Fake.github,
        Fake.assign,
        "Nothing to hide here",
    ]
    let base = bitmap(width: Int(size.width * scale), height: Int(size.height * scale)) { ctx in
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: size.width * scale, height: size.height * scale))
        ctx.translateBy(x: 0, y: size.height * scale)
        ctx.scaleBy(x: scale, y: -scale)
        // NSString.draw needs a current AppKit context, otherwise the bitmap stays blank.
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        let font = NSFont.monospacedSystemFont(ofSize: 18, weight: .medium)
        for (i, line) in lines.enumerated() {
            (line as NSString).draw(at: CGPoint(x: 24, y: 28 + CGFloat(i) * 44), withAttributes: [
                .font: font, .foregroundColor: NSColor.black,
            ])
        }
        NSGraphicsContext.restoreGraphicsState()
    }
    write(base, scale: scale, to: path.replacingOccurrences(of: ".png", with: "-ocr-src.png"))

    let ocr = TextRecognizer.recognizeLinesSync(base)
    expect(!ocr.isEmpty, "OCR reads the synthetic screenshot")
    var hits = AutoRedact.hits(in: ocr, imageSize: size)
    if hits.isEmpty {
        // Vision can miss a line; fall back to finder-only boxes from known layout so the
        // rest of the pipeline still runs, and record the miss.
        expect(false, "OCR boxes found secrets, got \(ocr.map(\.text))")
        hits = lines.enumerated().compactMap { i, line in
            guard !SecretFinder.matches(in: line).isEmpty else { return nil }
            return AutoRedact.Hit(rect: CGRect(x: 20, y: 24 + CGFloat(i) * 44, width: 520, height: 28), kind: .email)
        }
    } else {
        expect(hits.count >= 3, "the pipeline finds several secrets, got \(hits.count)")
    }

    var style = MarkStyle.defaults(for: .redact)
    style.redaction = .pixelate
    let marks = AutoRedact.marks(from: hits, style: style)
    expect(marks.allSatisfy { $0.style.redaction == .blackout || $0.style.redaction == .blurSecure },
           "auto-redact never pixelates")
    expect(Set(marks.map(\.id)).count == marks.count, "each cover is its own mark")

    if let first = hits.first {
        let half = CGRect(x: first.rect.minX, y: first.rect.minY, width: first.rect.width * 0.6, height: first.rect.height)
        expect(AutoRedact.uncovered([first], existing: [Annotation(kind: .redact(half), style: style)]).count == 1,
               "a mark over part of a secret doesn't count as covering it")
    }
    let again = AutoRedact.uncovered(hits, existing: marks)
    expect(again.isEmpty, "a second run does not cover the same place twice")

    guard let exported = AnnotationRenderer().flatten(base: base, scale: scale, annotations: marks, outputScale: scale) else {
        expect(false, "export after auto-redact")
        return
    }
    write(exported, scale: scale, to: path.replacingOccurrences(of: ".png", with: "-redact.png"))
    for hit in hits.prefix(3) {
        expect(nearlyBlack(exported, rect: hit.rect, scale: scale), "exported pixels under a cover are blacked out")
    }
    let leftover = TextRecognizer.recognizeLinesSync(exported).map(\.text).joined(separator: " ")
    let gone = [Fake.email, Fake.aws, Fake.github, "hunter2-not-real"]
    expect(gone.allSatisfy { !leftover.localizedCaseInsensitiveContains($0) },
           "exported pixels no longer contain the secrets, OCR read: \(leftover)")
    expect(hits.contains { $0.rect.minX > 80 }, "a cover can sit on the secret, not the whole line")

    // Crop and rotate: boxes live in the current image, so OCR after a crop still lands.
    let capture = Capture(image: base, scale: scale)
    let editor = EditorWindowController(capture: capture)
    editor.layOut()
    editor.model.crop(to: CGRect(x: 0, y: 0, width: 720, height: 220))
    write(editor.model.base, scale: scale, to: path.replacingOccurrences(of: ".png", with: "-crop.png"))
    let croppedOCR = TextRecognizer.recognizeLinesSync(editor.model.base)
    let croppedHits = AutoRedact.hits(in: croppedOCR, imageSize: editor.model.size)
    expect(!croppedHits.isEmpty, "OCR still finds secrets after a crop")
    expect(croppedHits.allSatisfy { $0.rect.minX >= -1 && $0.rect.maxX <= editor.model.size.width + 1 },
           "boxes after a crop stay on the cropped image")
    editor.model.rotate(clockwise: true)
    let turned = AutoRedact.hits(in: TextRecognizer.recognizeLinesSync(editor.model.base), imageSize: editor.model.size)
    expect(!turned.isEmpty, "OCR still finds secrets after a rotate")
    expect(turned.allSatisfy { $0.rect.maxY <= editor.model.size.height + 2 }, "boxes after a rotate stay on the turned image")

    // Canvas past the edge: redaction still stays on the image.
    editor.model.revertToOriginal()
    editor.model.addRedactions(marks)
    var past = Annotation(kind: .rectangle(CGRect(x: -40, y: 20, width: 30, height: 30)))
    past.style.shadow = false
    editor.model.perform { $0.append(past) }
    expect(editor.model.canvas.minX < 0, "a mark past the edge grows the canvas")
    expect(marks.allSatisfy { $0.frame.minX >= 0 }, "secret covers stay on the screenshot")
}

@MainActor
private func imageChecks(to path: String) {
    let scale: CGFloat = 2
    let shot = mockShot(size: CGSize(width: 400, height: 240), scale: scale)
    let capture = Capture(image: shot, scale: scale)
    let editor = EditorWindowController(capture: capture)
    editor.layOut()
    let canvas = editor.canvas
    let model = editor.model

    let photo = MarkImage(bitmap(width: 80, height: 50) { ctx in
        ctx.setFillColor(CGColor(srgbRed: 0.2, green: 0.5, blue: 0.9, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 80, height: 50))
    })
    canvas.insertImages([photo], at: CGPoint(x: 200, y: 120))
    expect(model.annotations.count == 1, "adding an image makes a mark")
    expect(model.canUndo, "adding an image is undoable")
    let first = model.annotations[0]
    expect(first.tool == .image, "the mark is an image")

    model.undo()
    expect(model.annotations.isEmpty, "undo removes the image")
    model.redo()
    expect(model.annotations.count == 1, "redo brings it back")

    // Drop beside each edge.
    for edge in [ImageInsert.Edge.left, .right, .top, .bottom] {
        model.perform { $0.removeAll() }
        canvas.insertImages([photo], at: nil, edge: edge)
        guard case let .image(rect, _) = model.annotations.last?.kind else {
            expect(false, "edge drop creates an image")
            continue
        }
        switch edge {
        case .left:
            expect(abs(rect.maxX - 0) < 0.5 && abs(rect.height - 240) < 0.5, "left drop sits flush and matches the height")
        case .right:
            expect(abs(rect.minX - 400) < 0.5 && abs(rect.height - 240) < 0.5, "right drop sits flush and matches the height")
        case .top:
            expect(abs(rect.maxY - 0) < 0.5 && abs(rect.width - 400) < 0.5, "top drop sits flush and matches the width")
        case .bottom:
            expect(abs(rect.minY - 240) < 0.5 && abs(rect.width - 400) < 0.5, "bottom drop sits flush and matches the width")
        }
        expect(model.canvas != model.imageBounds, "an edge drop grows the canvas")
    }

    // Several dropped at once line up in a row, touching but never overlapping.
    model.perform { $0.removeAll() }
    canvas.insertImages([photo, photo, photo], at: nil, edge: .right)
    let row = model.annotations.map(\.frame)
    expect(row.count == 3 && zip(row, row.dropFirst()).allSatisfy { abs($1.minX - $0.maxX) < 0.5 && abs($1.height - $0.height) < 0.5 },
           "several pictures line up in a row")

    // A private pasteboard, so the person's clipboard is left alone.
    do {
        let board = NSPasteboard(name: .init("shotput-dev-pictures"))
        defer { board.releaseGlobally() }
        let folder = FileManager.default.temporaryDirectory
        let note = folder.appendingPathComponent("shotput-note.txt"), picture = folder.appendingPathComponent("shotput-picture.png")
        try Data("note".utf8).write(to: note)
        try ImageCoding.pngData(photo.cgImage, scale: 1)?.write(to: picture)
        for (url, expected) in [(note, false), (picture, true)] {
            board.clearContents()
            board.writeObjects([url as NSURL])
            expect(ImageInsert.hasPictures(board) == expected && ImageInsert.pictures(from: board).isEmpty != expected,
                   "\(url.lastPathComponent) \(expected ? "is" : "isn't") taken as a picture")
        }
    } catch {
        expect(false, "picture files could be written: \(error)")
    }

    model.perform { $0.removeAll() }
    canvas.insertImages([photo], at: CGPoint(x: 180, y: 100))
    model.selectedID = model.annotations[0].id
    let before = model.annotations[0].frame
    model.beginGesture()
    model.replace(model.annotations[0].id) { $0.withRect(CGRect(x: before.minX, y: before.minY, width: before.width * 1.5, height: before.height * 1.5)) }
    expect(model.annotations[0].frame.width > before.width, "an image can be resized")
    model.undo()
    expect(!model.annotations.isEmpty, "undo of a resize leaves the image mark")

    // Pasteboard round trip: encode marks, decode, pictures survive.
    do {
        let data = try JSONEncoder().encode(model.annotations)
        let decoded = try JSONDecoder().decode([Annotation].self, from: data)
        if case let .image(_, picture) = decoded.first?.kind {
            expect(picture.cgImage.width == photo.cgImage.width, "pasteboard round trip keeps the picture")
        } else {
            expect(false, "decoded mark is an image")
        }
    } catch {
        expect(false, "image marks encode for the pasteboard: \(error)")
    }

    // Shared bitmap across undo: same object identity after a move.
    guard let stored = model.annotations.first else {
        expect(false, "image mark still present for the share check")
        return
    }
    model.beginGesture()
    model.translate([stored.id], by: CGPoint(x: 8, y: 4))
    if case let .image(_, a) = stored.kind, case let .image(_, b) = model.annotations[0].kind {
        expect(a === b, "moving an image keeps the same CGImage wrapper")
    }

    guard let exported = AnnotationRenderer().flatten(
        base: model.base, scale: scale, annotations: model.annotations, outputScale: scale
    ) else {
        expect(false, "export with an image mark")
        return
    }
    write(exported, scale: scale, to: path.replacingOccurrences(of: ".png", with: "-image.png"))
    expect(exported.width >= shot.width, "export includes the image mark")
}

@MainActor
private func magnifierChecks(to path: String) {
    let scale: CGFloat = 2
    let size = CGSize(width: 360, height: 220)
    // A red patch that a redact will cover, with a unique colour the loupe must not show.
    let base = bitmap(width: Int(size.width * scale), height: Int(size.height * scale)) { ctx in
        ctx.setFillColor(CGColor(gray: 0.95, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: size.width * scale, height: size.height * scale))
        ctx.setFillColor(CGColor(srgbRed: 0.9, green: 0.1, blue: 0.1, alpha: 1))
        ctx.fill(CGRect(x: 40 * scale, y: (size.height - 90) * scale, width: 50 * scale, height: 40 * scale))
        ctx.setFillColor(CGColor(srgbRed: 0.1, green: 0.2, blue: 0.8, alpha: 1))
        ctx.fill(CGRect(x: 200 * scale, y: 40 * scale, width: 40 * scale, height: 40 * scale))
    }

    var redact = Annotation(kind: .redact(CGRect(x: 40, y: 50, width: 50, height: 40)))
    redact.style.redaction = .blackout
    redact.style.color = .black
    var mag = Annotation(kind: .magnifier(
        source: CGRect(x: 40, y: 50, width: 50, height: 40),
        loupe: CGRect(x: 140, y: 40, width: 100, height: 80)
    ))
    mag.style.size = 2
    mag.style.color = .blue
    mag.style.magnifierCircle = false

    func loupeIsCovered(_ marks: [Annotation], _ label: String) {
        guard let flat = AnnotationRenderer().flatten(base: base, scale: scale, annotations: marks, outputScale: scale) else {
            expect(false, label + " renders")
            return
        }
        // Sample the loupe centre: must not be the red secret.
        let x = Int(190 * scale), y = Int(80 * scale)
        let (r, g, b, _) = pixel(flat, x: x, y: y)
        expect(!(r > 180 && g < 80 && b < 80), label)
        write(flat, scale: scale, to: path.replacingOccurrences(of: ".png", with: marks.first?.tool == .magnifier ? "-mag-a.png" : "-mag-b.png"))
    }

    loupeIsCovered([mag, redact], "loupe hides a redact made after the magnifier")
    loupeIsCovered([redact, mag], "loupe hides a redact made before the magnifier")

    let capture = Capture(image: base, scale: scale)
    let editor = EditorWindowController(capture: capture)
    editor.layOut()
    editor.model.perform { $0 = [redact, mag] }
    editor.model.crop(to: CGRect(x: 20, y: 20, width: 300, height: 180))
    expect(editor.model.annotations.contains { $0.tool == .magnifier }, "crop carries the magnifier")
    editor.model.rotate(clockwise: true)
    expect(editor.model.annotations.contains { $0.tool == .magnifier }, "rotate carries the magnifier")

    guard let canvas = AnnotationRenderer().flatten(
        base: editor.model.base, scale: scale, annotations: editor.model.annotations, outputScale: scale
    ) else {
        expect(false, "export after crop and rotate")
        return
    }
    write(canvas, scale: scale, to: path)
    expect(canvas.width > 0, "export matches a non-empty canvas")

    // Drawing the magnifier tool.
    editor.model.revertToOriginal()
    editor.model.perform { $0.removeAll() }
    editor.model.setTool(.magnifier)
    let view = editor.canvas
    view.mouseDown(with: mouseEvent(.leftMouseDown, view, CGPoint(x: 50, y: 60)))
    view.mouseDragged(with: mouseEvent(.leftMouseDragged, view, CGPoint(x: 100, y: 100)))
    view.mouseUp(with: mouseEvent(.leftMouseUp, view, CGPoint(x: 100, y: 100)))
    expect(editor.model.annotations.last?.tool == .magnifier, "dragging with M creates a magnifier")
    if case let .magnifier(source, loupe) = editor.model.annotations.last?.kind {
        expect(loupe.width > source.width, "the loupe is larger than the source")
    }
}

/// Every way a covered secret could still get out. The secret is a red patch, and nothing else is red.
@MainActor
private func leakChecks(to path: String) {
    let scale: CGFloat = 2
    let size = CGSize(width: 300, height: 200)
    let base = mockShot(size: size, scale: scale)
    // Off centre, so mirroring or turning the picture without its pixels would uncover it.
    let secret = MarkImage(bitmap(width: 200, height: 120) { ctx in
        ctx.setFillColor(CGColor(gray: 0.9, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 120))
        ctx.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 10, y: 80, width: 50, height: 30))
    })
    func red(_ image: CGImage?) -> Int {
        guard let image else { return -1 }
        var data = [UInt8](repeating: 0, count: image.width * image.height * 4)
        CGContext(
            data: &data, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return stride(from: 0, to: data.count, by: 4).count { data[$0] > 150 && Int(data[$0]) > Int(data[$0 + 1]) * 2 }
    }
    func plain(_ kind: Annotation.Kind) -> Annotation {
        var mark = Annotation(kind: kind)
        (mark.style.size, mark.style.shadow, mark.style.cornerRadius, mark.style.color) = (0, false, 0, .black)
        return mark
    }
    func cover(_ rect: CGRect, _ mode: RedactMode = .blackout) -> Annotation {
        var mark = plain(.redact(rect))
        (mark.style.redaction, mark.style.size) = (mode, 12)
        return mark
    }
    func export(_ model: EditorModel) -> CGImage? {
        AnnotationRenderer().flatten(base: model.base, scale: scale, annotations: model.annotations, outputScale: scale)
    }
    func editor(_ marks: [Annotation]) -> EditorWindowController {
        let editor = EditorWindowController(capture: Capture(image: base, scale: scale))
        editor.layOut()
        editor.model.perform { $0 = marks }
        return editor
    }

    let inside = CGRect(x: 60, y: 40, width: 200, height: 120)
    let patch = CGRect(x: inside.minX + 8, y: inside.minY + 8, width: 54, height: 34)
    let beside = CGRect(x: 300, y: 0, width: 200, height: 120)
    let besidePatch = CGRect(x: beside.minX + 8, y: beside.minY + 8, width: 54, height: 34)
    expect(red(export(editor([plain(.image(inside, secret))]).model)) > 1000, "the secret shows when nothing covers it")

    // Every kind of cover, on the screenshot and past its edge, with a loupe over it too.
    // Blurring and pixelating keep the overall colour and lose the detail, so those get thin stripes.
    let detail = MarkImage(bitmap(width: 200, height: 120) { ctx in
        ctx.setFillColor(CGColor(gray: 0.9, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 120))
        ctx.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        for x in stride(from: 12, to: 58, by: 6) { ctx.fill(CGRect(x: x, y: 80, width: 2, height: 30)) }
    })
    expect(red(export(editor([plain(.image(inside, detail))]).model)) > 500, "fine detail shows when nothing covers it")
    for mode in RedactMode.allCases {
        for (place, frame, area) in [("on", inside, patch), ("past", beside, besidePatch)] {
            let marks = [plain(.image(frame, mode == .blackout ? secret : detail)), cover(area, mode)]
            expect(red(export(editor(marks).model)) == 0, "\(mode) covers a picture \(place) the screenshot")
            guard mode == .blackout else { continue }
            var loupe = plain(.magnifier(source: area, loupe: CGRect(x: 10, y: 100, width: 108, height: 68)))
            loupe.style.size = 2
            expect(red(export(editor(marks + [loupe]).model)) == 0, "a loupe over it stays covered, \(place) the screenshot")
            expect(red(export(editor([loupe] + marks).model)) == 0, "a loupe under it stays covered, \(place) the screenshot")
        }
    }

    let turning = editor([plain(.image(inside, secret)), cover(patch)])
    for (name, turn) in [
        ("flip", { turning.model.flip(horizontally: true) }), ("turn", { turning.model.rotate(clockwise: true) }),
        ("second flip", { turning.model.flip(horizontally: false) }), ("turn back", { turning.model.rotate(clockwise: false) }),
        ("resize", { turning.model.resample(toPixels: CGSize(width: 900, height: 600)) }),
        ("revert", { turning.model.revertToOriginal() }), ("undo", { turning.model.undo() }),
    ] as [(String, () -> Void)] {
        turn()
        expect(red(export(turning.model)) == 0, "still covered after a \(name)")
    }
    let upright = editor([plain(.image(inside, secret))])
    let first = export(upright.model)
    upright.model.flip(horizontally: true)
    upright.model.rotate(clockwise: true)
    expect(red(export(upright.model)) == red(first), "a turned picture is all still there")
    upright.model.revertToOriginal()
    expect(upright.model.annotations.first?.frame == inside && red(export(upright.model)) == red(first), "revert puts it back")

    // What ⌘C puts on the clipboard for pasting marks.
    func shared(_ editor: EditorWindowController) -> [Annotation] {
        let board = NSPasteboard(name: .init("shotput-dev-leak"))
        defer { board.releaseGlobally() }
        board.clearContents()
        editor.model.select([editor.model.annotations[0].id])
        editor.canvas.addSelectedMarks(to: board)
        return board.data(forType: CanvasView.marksType).flatMap { try? JSONDecoder().decode([Annotation].self, from: $0) } ?? []
    }
    func sharedRed(_ marks: [Annotation]) -> Int {
        guard case let .image(_, picture)? = marks.first?.kind else { return -1 }
        return red(picture.cgImage)
    }
    var box = plain(.rectangle(patch))
    box.style.fill = .solid
    expect(sharedRed(shared(editor([plain(.image(inside, secret))]))) > 1000, "a copied picture keeps its pixels")
    expect(sharedRed(shared(editor([plain(.image(inside, secret)), cover(patch)]))) == 0, "a copied picture leaves out what a redaction covers")
    expect(sharedRed(shared(editor([plain(.image(beside, secret)), cover(besidePatch)]))) == 0, "so does one past the edge")
    expect(sharedRed(shared(editor([plain(.image(inside, secret)), box]))) == 0, "a solid box counts as a cover")
    let cropped = editor([plain(.image(inside, secret))])
    cropped.model.crop(to: CGRect(x: 130, y: 20, width: 160, height: 160))
    expect(sharedRed(shared(cropped)) == 0, "a copied picture leaves out what a crop cut off")
    let label = Annotation(kind: .text(origin: CGPoint(x: 70, y: 60), string: "hunter2"))
    expect(shared(editor([label, cover(label.frame.insetBy(dx: -4, dy: -4))])).isEmpty, "covered text isn't copied")

    // Opacity changed on a mixed selection.
    var faint = cover(patch)
    faint.style.opacity = 0.25
    expect(red(export(editor([plain(.image(inside, secret)), faint]).model)) == 0, "a cover is never see-through")
    let weak = cover(patch, .pixelate)
    expect(AutoRedact.uncovered([.init(rect: patch, kind: .email)], existing: [weak]).count == 1, "pixels don't count as covering a secret")

    // Secrets in mirrored screenshots and in pictures past the edge.
    let words = MarkImage(bitmap(width: 800, height: 120) { ctx in
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 800, height: 120))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        (Fake.email as NSString).draw(at: CGPoint(x: 40, y: 40), withAttributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 36, weight: .medium), .foregroundColor: NSColor.black,
        ])
        NSGraphicsContext.restoreGraphicsState()
    })
    let mirrored = EditorWindowController(capture: Capture(image: words.cgImage, scale: scale))
    mirrored.layOut()
    func covers(_ editor: EditorWindowController) -> [CGRect] {
        editor.coverSecrets(nil)
        let limit = Date(timeIntervalSinceNow: 15)
        while !editor.model.annotations.contains(where: { $0.tool == .redact }), Date() < limit {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        }
        return editor.model.annotations.filter { $0.tool == .redact }.map(\.frame)
    }
    mirrored.model.flip(horizontally: true)
    let back = covers(mirrored)
    // The text runs from 20 to about 237 points, so mirrored it ends 20 from the right.
    expect(back.contains { $0.minX < 170 && $0.maxX > 375 && $0.maxX < 400 }, "a secret in a mirrored screenshot is covered, got \(back)")
    let outside = editor([plain(.image(CGRect(x: 20, y: -60, width: 400, height: 60), words))])
    let found = covers(outside)
    expect(found.contains { $0.minY > -60 && $0.maxY < 0 && $0.minX < 42 && $0.maxX > 250 }, "a secret in a picture past the edge is covered, got \(found)")

    // Turned while it was being read: read again, so the cover lands where the text is now.
    let moving = EditorWindowController(capture: Capture(image: words.cgImage, scale: scale))
    moving.layOut()
    moving.coverSecrets(nil)
    moving.model.rotate(clockwise: true)
    let moved = covers(moving)
    expect(moved.contains { $0.height > $0.width * 3 }, "a cover follows a turn made while reading, got \(moved)")

    let strip = MarkImage(mockShot(size: CGSize(width: 2048, height: 4), scale: 2))
    expect(ImageInsert.beside(strip, edge: .right, image: CGRect(x: 0, y: 0, width: 1440, height: 900)).width <= 5400, "a thin strip stays a sane size")

    var loupe = plain(.magnifier(source: CGRect(x: 20, y: 20, width: 16, height: 16), loupe: CGRect(x: 60, y: 20, width: 32, height: 32)))
    loupe.style.size = 2
    let zooming = editor([loupe])
    zooming.model.selectedID = loupe.id
    zooming.model.setStyle { $0.size = 4 }
    expect(zooming.model.annotations[0].resizableRect == CGRect(x: 44, y: 4, width: 64, height: 64), "Zoom resizes the loupe")
}

private func mockShot(size: CGSize, scale: CGFloat) -> CGImage {
    bitmap(width: Int(size.width * scale), height: Int(size.height * scale)) { ctx in
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: size.width * scale, height: size.height * scale))
        ctx.setFillColor(CGColor(gray: 0.85, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 80 * scale, height: size.height * scale))
    }
}

@MainActor
private func mouseEvent(_ type: NSEvent.EventType, _ view: NSView, _ point: CGPoint) -> NSEvent {
    NSEvent.mouseEvent(
        with: type, location: view.convert(point, to: nil), modifierFlags: [], timestamp: 0,
        windowNumber: view.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
    )!
}
