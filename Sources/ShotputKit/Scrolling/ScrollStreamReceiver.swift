import ScreenCaptureKit

/// The stream's serial output queue owns the stitcher and all preview work.
final class ScrollStreamReceiver: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "Shotput.ScrollCapture", qos: .userInitiated)
    private let lock = NSLock()
    private var closed = false
    private var stitcher: ScrollStitcher? = ScrollStitcher()
    private var lost = false
    private var reachedLimit = false
    private var nextPreview = DispatchTime.now()
    private var previewPending = false
    private let progress: @Sendable (Int, CGImage?, Bool, Bool) -> Void
    private let failed: @Sendable () -> Void

    init(progress: @escaping @Sendable (Int, CGImage?, Bool, Bool) -> Void, failed: @escaping @Sendable () -> Void) {
        self.progress = progress
        self.failed = failed
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        failed()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, !reachedLimit, !lock.withLock({ closed }), let stitcher,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int, let status = SCFrameStatus(rawValue: rawStatus) else { return }
        if status == .stopped {
            failed()
            return
        }
        guard status == .complete || status == .started, let pixels = sample.imageBuffer else { return }

        switch stitcher.ingest(pixels) {
        case .advanced:
            let recovered = lost
            lost = false
            publishPreview(immediately: recovered || !previewPending && DispatchTime.now() >= nextPreview)
        case .unchanged:
            if lost {
                lost = false
                progress(stitcher.pixelHeight, nil, false, false)
            }
        case .lost:
            if !lost {
                lost = true
                progress(stitcher.pixelHeight, nil, true, false)
            }
        case .limit:
            reachedLimit = true
            progress(stitcher.pixelHeight, nil, false, true)
        }
    }

    private func publishPreview(immediately: Bool) {
        if immediately {
            sendPreview()
        } else if !previewPending {
            previewPending = true
            queue.asyncAfter(deadline: nextPreview) { [weak self] in
                guard let self else { return }
                self.previewPending = false
                if DispatchTime.now() >= self.nextPreview { self.sendPreview() }
            }
        }
    }

    private func sendPreview() {
        guard !lock.withLock({ closed }), let stitcher else { return }
        nextPreview = .now() + .milliseconds(90)
        progress(stitcher.pixelHeight, stitcher.thumbnail(), lost, false)
    }

    func close(deliver: Bool, completion: @escaping @Sendable (CGImage?) -> Void) {
        lock.withLock { closed = true }
        queue.async {
            let stitcher = self.stitcher
            self.stitcher = nil
            if deliver { completion(stitcher?.image()) }
        }
    }
}
