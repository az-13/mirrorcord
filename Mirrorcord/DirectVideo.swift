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
    /// Every frame drawn makes WindowServer composite the window again, which is most of Mirrorcord's cost on an
    /// older Mac. So nothing is drawn while the window can't be seen, and at most `backgroundFPS` while another app
    /// has the focus. With Mirrorcord in front, every frame is drawn.
    private var windowVisible = true
    private var windowFocused = true
    private var lastDrawn: CFTimeInterval = 0
    static let backgroundFPS: Double = 30

    var enabled: Bool {
        get { lock.lock(); defer { lock.unlock() }; return isEnabled }
        set { lock.lock(); isEnabled = newValue; lock.unlock() }
    }

    /// From the main thread, whenever the window is shown, hidden, covered or (un)focused.
    func setWindow(visible: Bool, focused: Bool) {
        lock.lock(); windowVisible = visible; windowFocused = focused; lock.unlock()
    }

    /// Scrolling or pinching over the window works without focusing it: while that goes on, draw every frame.
    private var lastInput: CFTimeInterval = 0

    func noteInput() {
        lock.lock(); lastInput = CACurrentMediaTime(); lock.unlock()
    }

    /// On the capture's frame queue: whether this frame should be drawn at all. Frames that aren't drawn skip the
    /// status-bar painting too.
    func wantsFrame() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard isEnabled, windowVisible else { return false }
        let now = CACurrentMediaTime()
        let busy = windowFocused || now - lastInput < 1.5
        // A little slack, so a 60 fps feed halves cleanly instead of beating against the limit.
        if !busy, now - lastDrawn < 1 / Self.backgroundFPS - 0.004 { return false }
        lastDrawn = now
        return true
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
