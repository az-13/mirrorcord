import AppKit
import CoreImage
import CoreMedia

// The window's look: shaped like the phone, with a bar that shows on hover, a frosted-glass screen while it
// connects, and the picture sharpening in when it arrives.

// MARK: - The screen's corners

extension DeviceSpec {
    /// How round the screen's corners are, in the device's own points. Home-button models have square screens.
    var screenCornerRadius: CGFloat {
        let w = screenPoints.width
        switch kind {
        case .pad:
            // Home-button iPads (9.7, 10.2, 10.5-inch and the older Pros) have square screens; the rest are round.
            return [768, 810].contains(w) || (w == 834 && screenPoints.height == 1112) ? 0 : 18
        case .phone:
            switch cutout {
            case .none: return 0
            case .notch(let notch):
                if w == 375 { return notch == 226 || notch == 180 ? 44 : 39 }   // 12 and 13 mini; X, XS, 11 Pro
                if w == 414 { return notch == 230 ? 41.5 : 39 }                 // XR, 11; XS Max, 11 Pro Max
                return 47.33                                                    // 12 to 14, 16e
            case .island:
                return w >= 402 && w != 430 ? 62 : 55                           // 16 Pro and later; 14 Pro to 16
            }
        }
    }

    /// The corner radius of the window's phone, in Mac points, for a picture `width` points wide. Square screens
    /// still get the softly rounded corners of a Mac window.
    func windowCornerRadius(forWidth width: CGFloat) -> CGFloat {
        let scale = width / max(1, min(screenPoints.width, screenPoints.height))
        return max(screenCornerRadius * scale, 12)
    }
}

// MARK: - The waiting screen's colours

/// The colours behind "Connecting to…": a tiny, heavily blurred copy of the last picture Mirrorcord showed, so the
/// glass takes on the phone's own colours, like its wallpaper showing through. 24 x 42 pixels, too blurred to show
/// anything, and only kept on this Mac. Until there is one, a calm default gradient.
enum ScreenTint {
    private static var url: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Mirrorcord/ScreenTint.png")
    }

    private static let context = CIContext(options: [.cacheIntermediates: false])
    private static let queue = DispatchQueue(label: "io.github.az-13.mirrorcord.tint", qos: .utility)

    /// The saved colours, or the default gradient.
    static func image() -> CGImage {
        if let url, let source = CGImageSourceCreateWithURL(url as CFURL, nil),
           let image = CGImageSourceCreateImageAtIndex(source, 0, nil) {
            return image
        }
        return defaultImage
    }

    /// Indigo to blue to teal, with a soft glow: a stand-in until the phone has been seen once.
    static let defaultImage: CGImage = {
        let size = CGSize(width: 24, height: 42)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                            bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let colors = [CGColor(srgbRed: 0.09, green: 0.36, blue: 0.48, alpha: 1),
                      CGColor(srgbRed: 0.16, green: 0.20, blue: 0.52, alpha: 1),
                      CGColor(srgbRed: 0.42, green: 0.17, blue: 0.45, alpha: 1)] as CFArray
        let gradient = CGGradient(colorsSpace: space, colors: colors, locations: [0, 0.55, 1])!
        ctx.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])
        let glow = CGGradient(colorsSpace: space, colors: [CGColor(srgbRed: 1, green: 0.55, blue: 0.62, alpha: 0.55),
                                                            CGColor(srgbRed: 1, green: 0.55, blue: 0.62, alpha: 0)] as CFArray,
                              locations: [0, 1])!
        ctx.drawRadialGradient(glow, startCenter: CGPoint(x: 17, y: 31), startRadius: 0,
                               endCenter: CGPoint(x: 17, y: 31), endRadius: 14, options: [])
        return ctx.makeImage()!
    }()

    /// Keeps the colours of `pixelBuffer` (a frame from the phone). Off the caller's thread.
    static func save(from pixelBuffer: CVPixelBuffer) {
        queue.async {
            guard let url else { return }
            let frame = CIImage(cvPixelBuffer: pixelBuffer)
            let extent = frame.extent
            guard extent.width > 0, extent.height > 0 else { return }
            let small = frame.transformed(by: CGAffineTransform(scaleX: 24 / extent.width, y: 42 / extent.height))
            let blurred = small.clampedToExtent().applyingGaussianBlur(sigma: 2.5).cropped(to: small.extent)
            guard let image = context.createCGImage(blurred, from: small.extent),
                  let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { return }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            CGImageDestinationAddImage(dest, image, nil)
            CGImageDestinationFinalize(dest)
        }
    }
}

/// Picks one frame, a few seconds into each live picture, for `ScreenTint`. Thread-safe: frames arrive on the capture
/// or Wi-Fi queue.
final class TintSampler {
    private let lock = NSLock()
    private var due: CFTimeInterval?

    /// The picture just went live (or away).
    func live(_ isLive: Bool) {
        lock.lock(); due = isLive ? CACurrentMediaTime() + 3 : nil; lock.unlock()
    }

    /// For every frame: keeps this one's colours if it's time.
    func offer(_ sampleBuffer: CMSampleBuffer) {
        lock.lock()
        guard let due, CACurrentMediaTime() >= due else { lock.unlock(); return }
        self.due = nil
        lock.unlock()
        if let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) { ScreenTint.save(from: pixels) }
    }
}

// MARK: - Buttons

/// A capsule button on glass, like the ones on Apple's own full-window messages.
final class GlassButton: NSButton {
    private var hovering = false { didSet { refresh() } }
    /// The button's text (set this, not `title`).
    var label = "" { didSet { refresh() } }

    convenience init(_ label: String, target: AnyObject?, action: Selector?) {
        self.init(frame: .zero)
        self.label = label
        self.target = target
        self.action = action
        isBordered = false
        wantsLayer = true
        layer?.cornerCurve = .continuous
        setButtonType(.momentaryChange)
        focusRingType = .none
        refresh()
    }

    override var intrinsicContentSize: NSSize {
        let text = attributedTitle.size()
        return NSSize(width: ceil(text.width) + 32, height: 30)
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override var isHighlighted: Bool { didSet { refresh() } }

    private func refresh() {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        attributedTitle = NSAttributedString(string: label, attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: NSColor.white,
            .paragraphStyle: style,
        ])
        let alpha: CGFloat = isHighlighted ? 0.34 : hovering ? 0.27 : 0.2
        layer?.backgroundColor = NSColor(calibratedWhite: 1, alpha: alpha).cgColor
        invalidateIntrinsicContentSize()
    }
}

/// An icon button in the window's bar: white, with a soft rounded highlight under the pointer.
final class BarButton: NSButton {
    private var hovering = false { didSet { refresh() } }
    var tint = NSColor(calibratedWhite: 0.9, alpha: 1) { didSet { refresh() } }
    /// Dimmed when the phone can't take presses yet.
    var looksEnabled = true { didSet { refresh() } }

    convenience init(_ symbol: String, _ tip: String, target: AnyObject?, action: Selector?) {
        self.init(frame: .zero)
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
        toolTip = tip
        self.target = target
        self.action = action
        isBordered = false
        imagePosition = .imageOnly
        symbolConfiguration = .init(pointSize: 13, weight: .medium)
        setButtonType(.momentaryChange)
        focusRingType = .none
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.cornerCurve = .continuous
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 28).isActive = true
        heightAnchor.constraint(equalToConstant: 22).isActive = true
        refresh()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override var isHighlighted: Bool { didSet { refresh() } }

    private func refresh() {
        contentTintColor = looksEnabled ? tint : tint.withAlphaComponent(0.4)
        let alpha: CGFloat = isHighlighted ? 0.2 : hovering ? 0.12 : 0
        layer?.backgroundColor = NSColor(calibratedWhite: 1, alpha: alpha).cgColor
    }
}

// MARK: - The window's root view

/// The window's content: tells the controller when the pointer comes and goes, so the bar can show and hide.
final class PhoneWindowRoot: NSView {
    var onHover: ((Bool) -> Void)?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self))
    }

    override func mouseEntered(with event: NSEvent) { onHover?(true) }
    override func mouseExited(with event: NSEvent) { onHover?(false) }
}

/// The bar above the phone. Dragging it moves the window, like a title bar.
final class PhoneBar: NSView {
    override var mouseDownCanMoveWindow: Bool { true }
    override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
    override func mouseUp(with event: NSEvent) {
        if event.clickCount == 2 { window?.performZoom(nil) }
    }
}

extension NSView {
    /// Frosts whatever is behind this view (the picture, or the glass): the backdrop for the cards that go on the
    /// phone, instead of a dark dimming layer.
    func addFrostedBackdrop() {
        let frost = NSVisualEffectView()
        frost.blendingMode = .withinWindow
        frost.material = .hudWindow
        frost.state = .active
        frost.appearance = NSAppearance(named: .darkAqua)
        frost.translatesAutoresizingMaskIntoConstraints = false
        addSubview(frost, positioned: .below, relativeTo: nil)
        NSLayoutConstraint.activate([
            frost.leadingAnchor.constraint(equalTo: leadingAnchor), frost.trailingAnchor.constraint(equalTo: trailingAnchor),
            frost.topAnchor.constraint(equalTo: topAnchor), frost.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
}

extension NSWindow {
    /// The phone-shaped surface that cards (the connection choice, the Wi-Fi offers) go on, so they sit inside the
    /// phone's rounded corners and leave the bar above it usable.
    var phoneHost: NSView? {
        contentView?.subviews.first { $0 is MirrorView } ?? contentView
    }
}
