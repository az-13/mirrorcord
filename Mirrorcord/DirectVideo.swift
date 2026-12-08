import AVFoundation
import QuartzCore

extension UserDefaults {
    /// Draw the iPhone picture with `DirectVideo` (default) instead of the capture preview layer.
    /// `defaults write io.github.az-13.Mirrorcord directDisplay -bool NO` switches to the preview layer, live.
    @objc dynamic var directDisplay: Bool { bool(forKey: "directDisplay") }
}

/// Draws iPhone frames straight from the capture output: each frame goes to an `AVSampleBufferDisplayLayer` marked
/// "display immediately", so it appears at the Mac screen's next refresh with no queueing of its own.
final class DirectVideo {
    let layer = AVSampleBufferDisplayLayer()
    private let lock = NSLock()
    private var isEnabled = false

    var enabled: Bool {
        get { lock.lock(); defer { lock.unlock() }; return isEnabled }
        set { lock.lock(); isEnabled = newValue; lock.unlock() }
    }

    init() {
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = CGColor(gray: 0, alpha: 1)
    }

    /// Called on the capture's frame queue for every video sample.
    func enqueue(_ sampleBuffer: CMSampleBuffer) {
        guard enabled else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        if layer.status == .failed { layer.flush() }
        layer.enqueue(sampleBuffer)
    }
}
