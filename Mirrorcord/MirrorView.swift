import AppKit
import AVFoundation

/// Shows the live iPhone screen and turns mouse, trackpad and keyboard input into iPhone gestures.
final class MirrorView: NSView {
    let previewLayer = AVCaptureVideoPreviewLayer()
    /// Draws frames straight from the capture output (see DirectVideo). Which one shows: `usesDirectDisplay`.
    let direct = DirectVideo()
    var usesDirectDisplay = false {
        didSet {
            guard usesDirectDisplay != oldValue else { return }
            direct.enabled = usesDirectDisplay
            if !usesDirectDisplay { direct.layer.flushAndRemoveImage() }
            updateVideoLayers()
            Log.info("picture drawing: \(usesDirectDisplay ? "direct" : "preview layer")")
        }
    }
    weak var remote: RemoteControl?
    /// Size of the iPhone stream in pixels; used to find the letterboxed video rectangle.
    var videoSize = CGSize(width: 750, height: 1334) { didSet { needsLayout = true } }
    var isLive = false { didSet { overlay.isHidden = isLive; updateVideoLayers(); needsLayout = true } }

    // MARK: Real status bar

    /// Paints the phone's real time and battery over iOS's 9:41 in each frame (see StatusBarPainter).
    let statusBar = StatusBarPainter()

    /// Model, clock and battery from the device (nil until lockdown has answered).
    var deviceInfo: DeviceInfo? {
        didSet {
            guard let deviceInfo else { return }
            statusBar.update(info: deviceInfo)
            if deviceInfo.productType != oldValue?.productType || deviceInfo.deviceClass != oldValue?.deviceClass {
                needsLayout = true   // where the status bar is depends on the model
            }
        }
    }

    /// Show the real time and battery instead of iOS's 9:41 (Window > Show Real Time and Battery).
    var showsRealStatusBar = UserDefaults.standard.object(forKey: "showRealStatusBar") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(showsRealStatusBar, forKey: "showRealStatusBar")
            statusBar.enabled = showsRealStatusBar
        }
    }

    /// The connected model, or a best guess from the picture's shape until lockdown says which it is.
    var spec: DeviceSpec {
        let ratio = max(videoSize.width, videoSize.height) / max(1, min(videoSize.width, videoSize.height))
        let deviceClass = deviceInfo?.deviceClass ?? (ratio < 1.6 ? "iPad" : "iPhone")
        return DeviceSpec.lookup(productType: deviceInfo?.productType, deviceClass: deviceClass, videoSize: videoSize)
    }

    private func updateVideoLayers() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        previewLayer.isHidden = !isLive || usesDirectDisplay
        direct.layer.isHidden = !isLive || !usesDirectDisplay
        // The unused path does no work: the preview layer's own feed is switched off while frames are drawn directly.
        if let connection = previewLayer.connection, connection.isEnabled == usesDirectDisplay {
            connection.isEnabled = !usesDirectDisplay
        }
        CATransaction.commit()
    }

    private let overlay = EmptyStateView()
    private let toastView = ToastView()
    private let touchDot = CAShapeLayer()
    /// Draw a circle where you click (off unless turned on in Window > Show Clicks).
    var showsClicks = UserDefaults.standard.bool(forKey: "showClicks") {
        didSet { UserDefaults.standard.set(showsClicks, forKey: "showClicks"); if !showsClicks { hideDot() } }
    }

    // Drag/tap tracking
    private var downTimestamp: TimeInterval = 0
    private var downPointInView: CGPoint = .zero
    private var path: [TouchSample] = []
    private var maxDistance: CGFloat = 0
    // Scroll-to-swipe tracking
    private var scrollPath: [TouchSample] = []
    private var scrollStartTimestamp: TimeInterval = 0
    private var scrollOrigin: CGPoint = .zero
    private var scrollOffset: CGPoint = .zero
    /// True once a trackpad swipe has put its finger down on the iPhone (it's then streamed live, like a drag).
    private var scrollFingerDown = false
    /// A trackpad pinch in progress: where it's centred (view points) and how far it has opened (1 = as it started).
    private var pinchCenter: CGPoint?
    private var pinchScale: CGFloat = 1
    private var wheelTimer: Timer?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        previewLayer.videoGravity = .resizeAspect
        previewLayer.backgroundColor = NSColor.black.cgColor
        previewLayer.isHidden = true
        layer?.addSublayer(previewLayer)
        direct.layer.isHidden = true
        layer?.addSublayer(direct.layer)
        statusBar.enabled = showsRealStatusBar

        touchDot.fillColor = NSColor.white.withAlphaComponent(0.35).cgColor
        touchDot.strokeColor = NSColor.white.withAlphaComponent(0.8).cgColor
        touchDot.lineWidth = 1.5
        touchDot.isHidden = true
        layer?.addSublayer(touchDot)

        overlay.translatesAutoresizingMaskIntoConstraints = false
        addSubview(overlay)
        toastView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(toastView)
        NSLayoutConstraint.activate([
            overlay.leadingAnchor.constraint(equalTo: leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: trailingAnchor),
            overlay.topAnchor.constraint(equalTo: topAnchor),
            overlay.bottomAnchor.constraint(equalTo: bottomAnchor),
            toastView.centerXAnchor.constraint(equalTo: centerXAnchor),
            toastView.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            toastView.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -24),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewLayer.frame = bounds
        direct.layer.frame = bounds
        CATransaction.commit()
        statusBar.setGeometry(isLive ? .make(spec: spec, pictureSize: videoSize) : nil)
    }

    func showEmptyState(symbol: String, title: String, detail: String, button: (String, () -> Void)? = nil, busy: Bool = false) {
        overlay.configure(symbol: symbol, title: title, detail: detail, button: button, busy: busy)
    }

    func toast(_ text: String) { toastView.show(text) }

    func flash() {
        let white = CALayer()
        white.frame = videoRect
        white.backgroundColor = NSColor.white.cgColor
        white.opacity = 0
        layer?.addSublayer(white)
        let anim = CAKeyframeAnimation(keyPath: "opacity")
        anim.values = [0, 0.8, 0]
        anim.duration = 0.35
        white.add(anim, forKey: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { white.removeFromSuperlayer() }
    }

    // MARK: Geometry

    /// Where the iPhone image actually is inside the view (aspect-fit, possibly letterboxed).
    var videoRect: CGRect { AVMakeRect(aspectRatio: videoSize, insideRect: bounds) }

    /// View point -> (0...1, 0...1) on the iPhone screen, top-left origin. Nil when outside the image.
    func normalized(_ p: CGPoint, clamp: Bool = false) -> CGPoint? {
        let r = videoRect
        guard r.width > 0, r.height > 0 else { return nil }
        var x = (p.x - r.minX) / r.width
        var y = (p.y - r.minY) / r.height   // view is flipped: y grows downward, like iOS
        if clamp {
            x = min(max(x, 0.001), 0.999); y = min(max(y, 0.001), 0.999)
        } else if x < 0 || x > 1 || y < 0 || y > 1 {
            return nil
        }
        return CGPoint(x: x, y: y)
    }

    private func showDot(at p: CGPoint) {
        guard showsClicks else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        let d: CGFloat = 28
        touchDot.path = CGPath(ellipseIn: CGRect(x: p.x - d / 2, y: p.y - d / 2, width: d, height: d), transform: nil)
        touchDot.isHidden = false
        CATransaction.commit()
    }

    private func hideDot() { touchDot.isHidden = true }

    // MARK: Mouse: click = tap, hold = long press, drag = swipe (sent when you let go, with your real speed)

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let p = convert(event.locationInWindow, from: nil)
        guard isLive, let n = normalized(p) else { path = []; return }
        downTimestamp = event.timestamp
        downPointInView = p
        maxDistance = 0
        path = [TouchSample(x: n.x, y: n.y, t: 0)]
        showDot(at: p)
        remote?.liveTouch(.down, atNormalized: n)
    }

    override func mouseDragged(with event: NSEvent) {
        guard !path.isEmpty else { return }
        let p = convert(event.locationInWindow, from: nil)
        guard let n = normalized(p, clamp: true) else { return }
        maxDistance = max(maxDistance, hypot(p.x - downPointInView.x, p.y - downPointInView.y))
        path.append(TouchSample(x: n.x, y: n.y, t: event.timestamp - downTimestamp))
        showDot(at: p)
        remote?.liveTouch(.move, atNormalized: n)
    }

    override func mouseUp(with event: NSEvent) {
        hideDot()
        guard !path.isEmpty, let remote else { return }
        let held = event.timestamp - downTimestamp
        let start = path[0]
        let p = convert(event.locationInWindow, from: nil)
        let end = normalized(p, clamp: true) ?? CGPoint(x: path[path.count - 1].x, y: path[path.count - 1].y)
        remote.liveTouch(.up, atNormalized: maxDistance < 6 ? CGPoint(x: start.x, y: start.y) : end)
        // WebDriverAgent can't stream a finger, so it also gets the whole gesture once you let go.
        if maxDistance < 6 {
            remote.mouseGestureEnded(held < 0.45 ? .tap(x: start.x, y: start.y)
                                                 : .longPress(x: start.x, y: start.y, seconds: held))
        } else {
            path.append(TouchSample(x: end.x, y: end.y, t: max(held, (path.last?.t ?? 0) + 0.008)))
            remote.mouseGestureEnded(.drag(path: RemoteControl.simplify(path)))
        }
        path = []
    }

    /// Right-click = long press (opens context menus / jiggle mode on iPhone).
    override func rightMouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        guard isLive, let n = normalized(p) else { return }
        showDot(at: p)
        remote?.longPress(atNormalized: n, seconds: 0.8)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.hideDot() }
    }

    // MARK: Trackpad / wheel scroll = swipe

    override func scrollWheel(with event: NSEvent) {
        guard isLive, remote != nil else { return }
        direct.noteInput()
        if !event.momentumPhase.isEmpty { return }   // ignore macOS's inertia; iOS adds its own
        if pinchCenter != nil { return }   // two fingers on the trackpad are pinching, not swiping
        let p = convert(event.locationInWindow, from: nil)
        let r = videoRect
        guard r.width > 0, normalized(p) != nil || !scrollPath.isEmpty else { return }
        if event.hasPreciseScrollingDeltas, !event.phase.isEmpty {
            if event.phase.contains(.began) || event.phase.contains(.mayBegin) || scrollPath.isEmpty {
                liftScrollFinger()   // a gesture that never ended (focus lost mid-swipe) mustn't leave a finger down
                beginScroll(at: p, timestamp: event.timestamp)
            }
            // Trackpad: the iPhone finger moves the way your fingers move (fingers down = swipe down, e.g. Search),
            // whatever the Mac's "natural scrolling" setting. With it off, macOS reports the opposite direction.
            let sign: CGFloat = event.isDirectionInvertedFromDevice ? 1 : -1
            addScroll(dx: event.scrollingDeltaX * sign, dy: event.scrollingDeltaY * sign, timestamp: event.timestamp)
            // Live, like a mouse drag: the finger goes down once your fingers have moved a few points (so resting
            // them on the trackpad never taps), then follows every event, and lifts when they leave the trackpad.
            if !scrollFingerDown, hypot(scrollOffset.x, scrollOffset.y) >= 3, let start = scrollPath.first {
                scrollFingerDown = true
                remote?.liveTouch(.down, atNormalized: CGPoint(x: start.x, y: start.y))
            }
            if scrollFingerDown, let last = scrollPath.last {
                remote?.liveTouch(.move, atNormalized: CGPoint(x: last.x, y: last.y))
            }
            if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
                let path = scrollPath
                liftScrollFinger()
                // WebDriverAgent can't stream a finger, so it gets the whole swipe once it's over.
                if path.count >= 2, hypot(scrollOffset.x, scrollOffset.y) > 4 {
                    remote?.mouseGestureEnded(.drag(path: RemoteControl.simplify(path)))
                }
                scrollPath = []
            }
        } else {
            // Classic mouse wheel: each notch moves the finger ~40 points; send once the wheel stops.
            if scrollPath.isEmpty { beginScroll(at: p, timestamp: event.timestamp) }
            let scale: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 40
            addScroll(dx: event.scrollingDeltaX * scale, dy: event.scrollingDeltaY * scale, timestamp: event.timestamp)
            wheelTimer?.invalidate()
            wheelTimer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: false) { [weak self] _ in self?.endScroll() }
        }
    }

    // MARK: Trackpad pinch = two-finger pinch on the iPhone; smart zoom (two-finger double-tap) = double tap

    /// How far apart the two iPhone fingers start, as a share of the screen's width, and how much a trackpad pinch
    /// opens them: macOS reports a full pinch as roughly +1, which feels too small on a phone without a boost.
    static let pinchStartSpread: CGFloat = 0.2
    static let pinchBoost: CGFloat = 1.5

    override func magnify(with event: NSEvent) {
        guard isLive, let remote, remote.canPinch else { super.magnify(with: event); return }
        direct.noteInput()
        let p = convert(event.locationInWindow, from: nil)
        if event.phase.contains(.began) || (pinchCenter == nil && event.phase.contains(.changed)) {
            guard normalized(p) != nil else { return }
            liftScrollFinger()
            scrollPath = []
            pinchCenter = p
            pinchScale = 1
            let (a, b) = pinchFingers()
            remote.livePinch(.down, a, b)
        }
        guard pinchCenter != nil else { return }
        pinchScale = min(max(pinchScale * (1 + event.magnification), 0.2), 8)
        let (a, b) = pinchFingers()
        if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
            remote.livePinch(.up, a, b)
            pinchCenter = nil
        } else {
            remote.livePinch(.move, a, b)
        }
    }

    /// The two iPhone fingers for the pinch as it stands, side by side around where it started.
    private func pinchFingers() -> (CGPoint, CGPoint) {
        let center = pinchCenter ?? .zero
        let spread = min(max(pow(pinchScale, Self.pinchBoost), 0.3), 4.5)
        let half = videoRect.width * Self.pinchStartSpread * spread / 2
        let a = normalized(CGPoint(x: center.x - half, y: center.y), clamp: true) ?? .zero
        let b = normalized(CGPoint(x: center.x + half, y: center.y), clamp: true) ?? .zero
        return (a, b)
    }

    override func smartMagnify(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        guard isLive, let remote, let n = normalized(p) else { super.smartMagnify(with: event); return }
        direct.noteInput()
        remote.doubleTap(atNormalized: n)
    }

    /// Ends a live trackpad swipe on the iPhone where the finger is now.
    private func liftScrollFinger() {
        guard scrollFingerDown else { return }
        scrollFingerDown = false
        if let last = scrollPath.last { remote?.liveTouch(.up, atNormalized: CGPoint(x: last.x, y: last.y)) }
    }

    private func beginScroll(at p: CGPoint, timestamp: TimeInterval) {
        scrollOrigin = p
        scrollOffset = .zero
        scrollStartTimestamp = timestamp
        if let n = normalized(p, clamp: true) { scrollPath = [TouchSample(x: n.x, y: n.y, t: 0)] }
    }

    private func addScroll(dx: CGFloat, dy: CGFloat, timestamp: TimeInterval) {
        guard !scrollPath.isEmpty else { return }
        scrollOffset.x += dx
        scrollOffset.y += dy
        let p = CGPoint(x: scrollOrigin.x + scrollOffset.x, y: scrollOrigin.y + scrollOffset.y)
        guard let n = normalized(p, clamp: true) else { return }
        let t = max(timestamp - scrollStartTimestamp, (scrollPath.last?.t ?? 0) + 0.008)
        scrollPath.append(TouchSample(x: n.x, y: n.y, t: t))
    }

    private func endScroll() {
        wheelTimer?.invalidate(); wheelTimer = nil
        defer { scrollPath = [] }
        guard scrollPath.count >= 2, hypot(scrollOffset.x, scrollOffset.y) > 4 else { return }
        var path = scrollPath
        // Wheel bursts can be near-instant; give the swipe a natural minimum duration.
        if let last = path.last, last.t < 0.12 {
            path = path.map { TouchSample(x: $0.x, y: $0.y, t: last.t > 0 ? $0.t / last.t * 0.12 : 0.12) }
            path[0].t = 0
        }
        remote?.drag(normalizedPath: path)
    }

    // MARK: Keyboard = iPhone keyboard (tap a text field first)

    override func keyDown(with event: NSEvent) {
        guard let remote, isLive else { super.keyDown(with: event); return }
        if event.modifierFlags.contains(.command) || event.modifierFlags.contains(.control) {
            super.keyDown(with: event); return
        }
        switch event.keyCode {
        case 51: remote.key(.backspace)
        case 117: remote.key(.forwardDelete)
        case 36, 76: remote.key(.enter)
        case 48: remote.key(.tab)
        case 53: remote.key(.escape)
        case 123: remote.key(.left)
        case 124: remote.key(.right)
        case 125: remote.key(.down)
        case 126: remote.key(.up)
        default:
            guard let chars = event.characters, !chars.isEmpty else { return }
            // Skip function keys (F1, Home, etc. arrive as private-use characters).
            if chars.unicodeScalars.contains(where: { (0xF700...0xF8FF).contains($0.value) }) { return }
            remote.key(.text(chars))
        }
    }

    /// Edit > Paste (⌘V) sends the Mac clipboard to the iPhone: typed if it's short plain text, otherwise
    /// put on the iPhone's clipboard.
    @objc func paste(_ sender: Any?) {
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else { return }
        remote?.paste(text)
    }

    override func validateProposedFirstResponder(_ responder: NSResponder, for event: NSEvent?) -> Bool { true }
}

// MARK: - Empty state ("Plug in your iPhone…")

final class EmptyStateView: NSView {
    private let icon = NSImageView()
    private let title = NSTextField(labelWithString: "")
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let spinner = NSProgressIndicator()
    private let button = NSButton(title: "", target: nil, action: nil)
    private var buttonAction: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor(calibratedWhite: 0.09, alpha: 1).cgColor
        icon.symbolConfiguration = .init(pointSize: 64, weight: .thin)
        icon.contentTintColor = NSColor(calibratedWhite: 0.75, alpha: 1)
        title.font = .systemFont(ofSize: 17, weight: .semibold)
        title.textColor = .white
        title.alignment = .center
        detail.font = .systemFont(ofSize: 13)
        detail.textColor = NSColor(calibratedWhite: 0.75, alpha: 1)
        detail.alignment = .center
        detail.maximumNumberOfLines = 0
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.appearance = NSAppearance(named: .darkAqua)
        button.bezelStyle = .rounded
        button.target = self
        button.action = #selector(buttonPressed)
        let stack = NSStackView(views: [icon, title, detail, spinner, button])
        stack.orientation = .vertical
        stack.spacing = 12
        stack.alignment = .centerX
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -40),
            detail.widthAnchor.constraint(lessThanOrEqualToConstant: 280),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Let clicks fall through except on the button.
        let hit = super.hitTest(point)
        return hit === button ? hit : (isHidden ? nil : self)
    }

    func configure(symbol: String, title: String, detail: String, button: (String, () -> Void)?, busy: Bool) {
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        self.title.stringValue = title
        self.detail.stringValue = detail
        if busy { spinner.startAnimation(nil); spinner.isHidden = false } else { spinner.stopAnimation(nil); spinner.isHidden = true }
        if let button {
            self.button.title = button.0
            buttonAction = button.1
            self.button.isHidden = false
        } else {
            self.button.isHidden = true
            buttonAction = nil
        }
    }

    @objc private func buttonPressed() { buttonAction?() }
}

// MARK: - Toast

final class ToastView: NSVisualEffectView {
    private let label = NSTextField(wrappingLabelWithString: "")
    private var hideWork: DispatchWorkItem?

    override init(frame: NSRect) {
        super.init(frame: frame)
        material = .hudWindow
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 10
        appearance = NSAppearance(named: .vibrantDark)
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = .white
        label.alignment = .center
        label.maximumNumberOfLines = 3
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -7),
        ])
        alphaValue = 0
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ text: String) {
        label.stringValue = text
        hideWork?.cancel()
        NSAnimationContext.runAnimationGroup { $0.duration = 0.15; animator().alphaValue = 1 }
        let work = DispatchWorkItem { [weak self] in
            NSAnimationContext.runAnimationGroup { $0.duration = 0.4; self?.animator().alphaValue = 0 }
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(2.5, Double(text.count) / 18), execute: work)
    }
}
