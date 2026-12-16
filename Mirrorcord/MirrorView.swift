import AppKit
import AVFoundation
import CoreImage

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
    var isLive = false {
        didSet {
            guard isLive != oldValue else { return }
            updateVideoLayers()
            needsLayout = true
            if isLive { reveal() } else { conceal() }
        }
    }

    /// How round the phone's corners are, in this view's points (set by the window as it resizes).
    var cornerRadius: CGFloat = 12 {
        didSet { layer?.cornerRadius = cornerRadius }
    }

    // MARK: Real status bar

    /// Paints the phone's real time and battery over iOS's 9:41 in each frame (see StatusBarPainter).
    let statusBar = StatusBarPainter()

    /// Model, clock and battery from the device (nil until lockdown has answered).
    var deviceInfo: DeviceInfo? {
        didSet {
            guard let deviceInfo else { return }
            statusBar.update(info: deviceInfo)
            if deviceInfo.productVersion != oldValue?.productVersion { overlay.refreshTint() }   // its wallpaper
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
    /// Holds the picture (both drawing paths), so it can be blurred as a whole while it arrives.
    private let pictureLayer = CALayer()
    /// How blurred the picture is when it first shows, in view points. iPhone Mirroring sharpens in from 25.
    static let revealBlurRadius: CGFloat = 25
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
    /// A trackpad flick too short to swipe on its own, waiting to see whether macOS's momentum follows.
    private var pendingFlick: (start: TouchSample, dx: Double, dy: Double, time: TimeInterval)?
    /// A swipe is being carried on to its minimum length; the next one waits for it to lift.
    private var finishingSwipe = false
    /// A trackpad pinch in progress: where it's centred (view points) and how far it has opened (1 = as it started).
    private var pinchCenter: CGPoint?
    private var pinchScale: CGFloat = 1
    private var wheelTimer: Timer?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor   // black once the picture is live
        layer?.masksToBounds = true
        layer?.cornerRadius = cornerRadius
        layer?.cornerCurve = .continuous
        previewLayer.videoGravity = .resizeAspect
        previewLayer.backgroundColor = NSColor.black.cgColor
        previewLayer.isHidden = true
        layerUsesCoreImageFilters = true   // the blur the picture sharpens out of
        layer?.addSublayer(pictureLayer)
        pictureLayer.addSublayer(previewLayer)
        direct.layer.isHidden = true
        pictureLayer.addSublayer(direct.layer)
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
        pictureLayer.frame = bounds
        previewLayer.frame = bounds
        direct.layer.frame = bounds
        CATransaction.commit()
        toastView.maxWidth = bounds.width - 24
        statusBar.setGeometry(isLive ? .make(spec: spec, pictureSize: videoSize) : nil)
    }

    func showEmptyState(symbol: String, title: String, detail: String, button: (String, () -> Void)? = nil, busy: Bool = false) {
        overlay.show(.message(symbol: symbol, title: title, detail: detail, button: button, busy: busy))
    }

    /// "Connecting to <name>", large, on the glass: what shows while the picture is on its way.
    func showConnecting(to name: String) { overlay.show(.connecting(name: name)) }

    /// Just the glass, with nothing on it (a card is about to go on top).
    func showGlass() { overlay.show(.blank) }

    // MARK: The picture arriving and leaving

    /// The picture is here. Like iPhone Mirroring: it fades in out of focus behind the glass, and comes into focus
    /// over about a second while the glass clears.
    private func reveal() {
        layer?.backgroundColor = NSColor.black.cgColor
        let clamp = CIFilter(name: "CIAffineClamp")!   // keeps the blur from darkening the edges
        clamp.setValue(NSAffineTransform(), forKey: "inputTransform")
        clamp.name = "clamp"
        let blur = CIFilter(name: "CIGaussianBlur")!
        blur.name = "blur"
        blur.setValue(Self.revealBlurRadius * (window?.backingScaleFactor ?? 2), forKey: kCIInputRadiusKey)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pictureLayer.removeAllAnimations()
        pictureLayer.filters = [clamp, blur]
        pictureLayer.opacity = 0
        CATransaction.commit()
        // The first frame takes a moment to be drawn: start once it's there.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self, self.isLive else { return }
            let radius = blur.value(forKey: kCIInputRadiusKey) as? CGFloat ?? Self.revealBlurRadius
            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self] in
                // Sharp now: take the filter off, so it costs nothing while you use the phone.
                guard let self, self.isLive, self.pictureLayer.animation(forKey: "focus") == nil else { return }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                self.pictureLayer.filters = nil
                CATransaction.commit()
            }
            // iPhone Mirroring drives this with a spring (its perceptualDuration 0.5, bounce 0), not a linear ramp,
            // so the picture settles into focus instead of sliding. Critically damped = no overshoot (bounce 0);
            // stiffness 120 with matched damping settles in about half a second.
            let focus = CASpringAnimation(keyPath: "filters.blur.inputRadius")
            focus.mass = 1
            focus.stiffness = 120
            focus.damping = 2 * sqrt(120)
            focus.initialVelocity = 0
            focus.fromValue = radius
            focus.toValue = 0
            focus.duration = focus.settlingDuration
            // Let the animation remove itself when it settles: the completion block then takes the whole blur filter
            // off, so nothing is evaluated per frame while you use the phone. (Keeping it on was the lag.)
            self.pictureLayer.setValue(0, forKeyPath: "filters.blur.inputRadius")
            self.pictureLayer.add(focus, forKey: "focus")
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.toValue = 1
            fade.duration = 0.35
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            self.pictureLayer.opacity = 1
            self.pictureLayer.add(fade, forKey: "fade")
            CATransaction.commit()
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.55
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                self.overlay.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                guard let self, self.isLive else { return }
                self.overlay.isHidden = true
            })
        }
    }

    /// The picture went away: back to the glass.
    private func conceal() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pictureLayer.removeAllAnimations()
        pictureLayer.filters = nil
        pictureLayer.opacity = 1
        CATransaction.commit()
        overlay.isHidden = false
        overlay.refreshTint()
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.25
            self.overlay.animator().alphaValue = 1
        }, completionHandler: { [weak self] in
            guard let self, !self.isLive else { return }
            self.layer?.backgroundColor = NSColor.clear.cgColor
        })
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

    /// Trackpad swipes have to be real swipes on the iPhone. A quick flick is mostly macOS's momentum, which isn't
    /// sent (iOS adds its own), so on its own it moves only a few points: the finger would go down and lift almost in
    /// place, and iOS would take it as a tap, opening whatever was under the pointer. So the finger goes down only
    /// after a real move, every swipe travels at least `swipeMinPoints` before it lifts, and a flick that's too short
    /// becomes a short swipe the way it was going, if macOS's momentum shows it was meant.
    static let swipeStartPoints: CGFloat = 8
    static let swipeMinPoints: CGFloat = 28
    static let flickPoints: CGFloat = 60

    /// The distance between two normalized points, in the iPhone's own points.
    private func phonePoints(_ a: TouchSample, _ b: TouchSample) -> CGFloat {
        let size = spec.screenPoints
        let landscape = videoRect.width > videoRect.height
        let w = landscape ? max(size.width, size.height) : min(size.width, size.height)
        let h = landscape ? min(size.width, size.height) : max(size.width, size.height)
        return hypot(CGFloat(b.x - a.x) * w, CGFloat(b.y - a.y) * h)
    }

    override func scrollWheel(with event: NSEvent) {
        guard isLive, remote != nil else { return }
        direct.noteInput()
        if !event.momentumPhase.isEmpty {
            // macOS's inertia isn't sent (iOS adds its own), but its start shows a short flick was meant.
            if event.momentumPhase.contains(.began), let flick = pendingFlick, event.timestamp - flick.time < 0.25 {
                sendFlick(flick)
            }
            pendingFlick = nil
            return
        }
        if pinchCenter != nil { return }   // two fingers on the trackpad are pinching, not swiping
        let p = convert(event.locationInWindow, from: nil)
        let r = videoRect
        guard r.width > 0, normalized(p) != nil || !scrollPath.isEmpty else { return }
        if event.hasPreciseScrollingDeltas, !event.phase.isEmpty {
            if event.phase.contains(.began) || event.phase.contains(.mayBegin) || scrollPath.isEmpty {
                liftScrollFinger()   // a gesture that never ended (focus lost mid-swipe) mustn't leave a finger down
                pendingFlick = nil
                beginScroll(at: p, timestamp: event.timestamp)
            }
            // Trackpad: the iPhone finger moves the way your fingers move (fingers down = swipe down, e.g. Search),
            // whatever the Mac's "natural scrolling" setting. With it off, macOS reports the opposite direction.
            let sign: CGFloat = event.isDirectionInvertedFromDevice ? 1 : -1
            addScroll(dx: event.scrollingDeltaX * sign, dy: event.scrollingDeltaY * sign, timestamp: event.timestamp)
            // Live, like a mouse drag: the finger goes down once your fingers have moved a few points (so resting
            // them on the trackpad never taps), then follows every event, and lifts when they leave the trackpad.
            if !scrollFingerDown, !finishingSwipe, let start = scrollPath.first, let last = scrollPath.last,
               phonePoints(start, last) >= Self.swipeStartPoints {
                scrollFingerDown = true
                remote?.liveTouch(.down, atNormalized: CGPoint(x: start.x, y: start.y))
            }
            if scrollFingerDown, let last = scrollPath.last {
                remote?.liveTouch(.move, atNormalized: CGPoint(x: last.x, y: last.y))
            }
            if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
                let path = scrollPath
                if scrollFingerDown {
                    finishSwipe()
                } else if event.phase.contains(.ended), remote?.usesWDA == false, let start = path.first,
                          let last = path.last, phonePoints(start, last) >= 0.5 {
                    pendingFlick = (start, last.x - start.x, last.y - start.y, event.timestamp)
                }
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

    /// Lifts the swipe's finger, first carrying it on the way it was going if it hasn't gone `swipeMinPoints` yet, over
    /// a few frames, so iOS sees a swipe, not a tap.
    private func finishSwipe() {
        guard scrollFingerDown, let start = scrollPath.first, let last = scrollPath.last else { liftScrollFinger(); return }
        let distance = phonePoints(start, last)
        guard distance > 0.01, distance < Self.swipeMinPoints else {
            Log.info(String(format: "swipe: %.0f pt", distance))
            liftScrollFinger()
            return
        }
        Log.info(String(format: "swipe: %.0f pt, carried on to %.0f", distance, Self.swipeMinPoints))
        let k = Double(Self.swipeMinPoints / distance)
        scrollFingerDown = false   // this swipe's own steps finish it
        finishingSwipe = true
        for (i, f) in [0.4, 0.75, 1.0].enumerated() {
            let p = CGPoint(x: min(max(start.x + (last.x - start.x) * (1 + (k - 1) * f), 0), 1),
                            y: min(max(start.y + (last.y - start.y) * (1 + (k - 1) * f), 0), 1))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.016 * Double(i + 1)) { [weak self] in
                self?.remote?.liveTouch(.move, atNormalized: p)
                if f == 1.0 {
                    self?.remote?.liveTouch(.up, atNormalized: p)
                    self?.finishingSwipe = false
                }
            }
        }
    }

    /// A flick too short to swipe on its own: a short swipe the way it went (the iPhone adds its own inertia).
    private func sendFlick(_ flick: (start: TouchSample, dx: Double, dy: Double, time: TimeInterval)) {
        let unit = phonePoints(flick.start, TouchSample(x: flick.start.x + flick.dx, y: flick.start.y + flick.dy, t: 0))
        guard unit > 0 else { return }
        let k = Double(Self.flickPoints / unit)
        let end = TouchSample(x: min(max(flick.start.x + flick.dx * k, 0), 1), y: min(max(flick.start.y + flick.dy * k, 0), 1), t: 0.07)
        let mid = TouchSample(x: (flick.start.x + end.x) / 2, y: (flick.start.y + end.y) / 2, t: 0.035)
        Log.info(String(format: "swipe: a %.0f pt flick, sent as a %.0f pt swipe", unit, Self.flickPoints))
        remote?.drag(normalizedPath: [TouchSample(x: flick.start.x, y: flick.start.y, t: 0), mid, end])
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

// MARK: - The glass ("Connecting to iPhone", "Plug in your iPhone…")

/// What fills the phone while there's no picture: the default Light wallpaper of the phone's iOS version (see
/// `PhoneWallpaper`), and on it either "Connecting to <name>" in large type or a short message with a button, in dark
/// or white text to suit the wallpaper.
final class EmptyStateView: NSView {
    enum Content {
        case blank
        case connecting(name: String)
        case message(symbol: String, title: String, detail: String, button: (String, () -> Void)?, busy: Bool)
    }

    private let tint = NSView()
    private let scrim = NSView()
    private let content = NSStackView()
    private let icon = NSImageView()
    private let caption = NSTextField(labelWithString: "")
    private let title = NSTextField(wrappingLabelWithString: "")
    /// The name while connecting, filling with white from the bottom up.
    private let connectingName = FillingText()
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let spinner = NSProgressIndicator()
    private let button = GlassButton("", target: nil, action: nil)
    private var buttonAction: (() -> Void)?
    /// What's on the glass now, to tell a real change (crossfaded) from the same message again (left alone).
    private var shown = ""

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        appearance = NSAppearance(named: .darkAqua)

        tint.wantsLayer = true
        tint.layer?.contentsGravity = .resizeAspectFill
        tint.layer?.magnificationFilter = .linear
        scrim.wantsLayer = true
        for v in [tint, scrim] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
            NSLayoutConstraint.activate([
                v.leadingAnchor.constraint(equalTo: leadingAnchor), v.trailingAnchor.constraint(equalTo: trailingAnchor),
                v.topAnchor.constraint(equalTo: topAnchor), v.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
        }

        icon.symbolConfiguration = .init(pointSize: 40, weight: .light)
        caption.font = .systemFont(ofSize: 13, weight: .medium)
        caption.alignment = .center
        title.alignment = .center
        title.maximumNumberOfLines = 2   // "Looking for your iPhone SE (2nd generation)…" takes two lines
        detail.font = .systemFont(ofSize: 13)
        detail.alignment = .center
        detail.maximumNumberOfLines = 0
        // Long names and messages truncate or wrap; they never push the window wider than the phone.
        for label in [caption, title, detail] { label.setContentCompressionResistancePriority(.init(490), for: .horizontal) }
        spinner.style = .spinning
        spinner.controlSize = .small
        button.target = self
        button.action = #selector(buttonPressed)

        for v in [icon, caption, connectingName, title, detail, spinner, button] as [NSView] { content.addArrangedSubview(v) }
        content.orientation = .vertical
        content.alignment = .centerX
        content.spacing = 10
        content.setCustomSpacing(2, after: caption)
        content.setCustomSpacing(14, after: icon)
        content.setCustomSpacing(18, after: detail)
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.centerXAnchor.constraint(equalTo: centerXAnchor),
            // A little above the middle, where the eye goes on a phone.
            NSLayoutConstraint(item: content, attribute: .centerY, relatedBy: .equal, toItem: self,
                               attribute: .centerY, multiplier: 0.86, constant: 0),
            content.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -48),
            title.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -48),
            connectingName.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -40),
            detail.widthAnchor.constraint(lessThanOrEqualToConstant: 270),
        ])
        refreshTint()
        if isLightStyle == nil { isLightStyle = false; applyTextStyle() }
        show(.blank)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Let clicks fall through except on the button.
        guard !isHidden else { return nil }
        let hit = super.hitTest(point)
        return hit === button ? hit : self
    }

    /// Shows the wallpaper for the phone's iOS version (the last one it reported), with text to suit.
    func refreshTint() {
        let look = PhoneWallpaper.current()
        tint.layer?.contents = look.image
        guard look.isLight != isLightStyle else { return }
        isLightStyle = look.isLight
        applyTextStyle()
    }

    private var isLightStyle: Bool?

    /// Dark text on a light wallpaper, white text (softly shadowed, on a faint shade) on a darker one.
    private func applyTextStyle() {
        let light = isLightStyle ?? false
        appearance = NSAppearance(named: light ? .aqua : .darkAqua)
        scrim.layer?.backgroundColor = NSColor(calibratedWhite: 0, alpha: light ? 0 : 0.12).cgColor
        let ink: (CGFloat) -> NSColor = { light ? NSColor(calibratedWhite: 0, alpha: $0) : NSColor(calibratedWhite: 1, alpha: $0) }
        var shadow: NSShadow?
        if !light {
            shadow = NSShadow()
            shadow?.shadowColor = NSColor(calibratedWhite: 0, alpha: 0.35)
            shadow?.shadowBlurRadius = 10
            shadow?.shadowOffset = NSSize(width: 0, height: -1)
        }
        icon.contentTintColor = ink(light ? 0.8 : 1)
        caption.textColor = ink(light ? 0.6 : 0.75)
        title.textColor = ink(light ? 0.85 : 1)
        detail.textColor = ink(light ? 0.62 : 0.78)
        connectingName.isDark = light
        for v in [icon, caption, title, detail, connectingName] as [NSView] { v.shadow = shadow }
    }

    func show(_ new: Content) {
        let key: String
        switch new {
        case .blank: key = "blank"
        case .connecting(let name): key = "connecting \(name)"
        case .message(let symbol, let title, let detail, let button, let busy):
            key = [symbol, title, detail, button?.0 ?? "", busy ? "busy" : ""].joined(separator: "|")
        }
        if case .message(_, _, _, let button, _) = new { buttonAction = button?.1 }
        guard key != shown else { return }
        let first = shown.isEmpty
        shown = key
        guard !first, window != nil, !isHidden else { apply(new); return }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.12
            self.content.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            self?.apply(new)
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.25
                self?.content.animator().alphaValue = 1
            }
        })
    }

    private func apply(_ new: Content) {
        icon.isHidden = true; caption.isHidden = true; title.isHidden = true
        detail.isHidden = true; button.isHidden = true
        connectingName.isHidden = true; connectingName.isFilling = false
        spinner.stopAnimation(nil); spinner.isHidden = true
        switch new {
        case .blank:
            break
        case .connecting(let name):
            caption.stringValue = "Connecting to"
            caption.isHidden = false
            connectingName.text = name
            connectingName.availableWidth = bounds.width - 40
            connectingName.isHidden = false
            connectingName.isFilling = true
        case .message(let symbol, let titleText, let detailText, let buttonInfo, let busy):
            icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            icon.isHidden = false
            title.font = .systemFont(ofSize: 20, weight: .semibold)
            title.stringValue = titleText
            title.isHidden = titleText.isEmpty
            detail.stringValue = detailText
            detail.isHidden = detailText.isEmpty
            if let buttonInfo {
                button.label = buttonInfo.0
                button.isHidden = false
            }
            if busy { spinner.isHidden = false; spinner.startAnimation(nil) }
        }
    }

    @objc private func buttonPressed() { buttonAction?() }

    override func layout() {
        super.layout()
        connectingName.availableWidth = bounds.width - 40
        let titleWidth = max(80, bounds.width - 48)
        if abs(title.preferredMaxLayoutWidth - titleWidth) > 0.5 { title.preferredMaxLayoutWidth = titleWidth }
    }
}

// MARK: - The name, filling in

/// Large text that starts faint and fills with white from the bottom up, then fades back and fills again, for as
/// long as `isFilling`: what the phone's name does while iPhone Mirroring connects. A long name is set smaller to fit
/// (down to 20 points), then cut short.
final class FillingText: NSView {
    var text = "" { didSet { guard text != oldValue else { return }; base.stringValue = text; fill.stringValue = text; fitFont() } }
    /// The most room the name may take; it shrinks to fit.
    var availableWidth: CGFloat = 300 { didSet { if abs(availableWidth - oldValue) > 0.5 { fitFont() } } }
    var isFilling = false { didSet { if isFilling != oldValue { restart() } } }
    /// Dark text (for a light background) instead of white.
    var isDark = false {
        didSet {
            base.textColor = isDark ? NSColor(calibratedWhite: 0, alpha: 0.22) : NSColor(calibratedWhite: 1, alpha: 0.32)
            fill.textColor = isDark ? NSColor(calibratedWhite: 0, alpha: 0.85) : .white
        }
    }

    static let fullSize: CGFloat = 28
    static let smallestSize: CGFloat = 20
    /// One round: fill (most of it), hold, fade back.
    static let cycle: CFTimeInterval = 2.4

    private let base = NSTextField(labelWithString: "")
    private let fill = NSTextField(labelWithString: "")
    private let fillHolder = NSView()
    private let sweep = CAGradientLayer()
    private var sweptHeight: CGFloat = -1

    override init(frame: NSRect) {
        super.init(frame: frame)
        base.textColor = NSColor(calibratedWhite: 1, alpha: 0.32)
        fill.textColor = .white
        for label in [base, fill] {
            label.alignment = .center
            label.lineBreakMode = .byTruncatingTail
            label.maximumNumberOfLines = 1
            label.setContentCompressionResistancePriority(.init(490), for: .horizontal)
            label.translatesAutoresizingMaskIntoConstraints = false
        }
        fillHolder.wantsLayer = true
        fillHolder.translatesAutoresizingMaskIntoConstraints = false
        addSubview(base)
        addSubview(fillHolder)
        fillHolder.addSubview(fill)
        for (outer, inner) in [(self as NSView, base as NSView), (self, fillHolder), (fillHolder, fill)] {
            NSLayoutConstraint.activate([
                inner.leadingAnchor.constraint(equalTo: outer.leadingAnchor),
                inner.trailingAnchor.constraint(equalTo: outer.trailingAnchor),
                inner.topAnchor.constraint(equalTo: outer.topAnchor),
                inner.bottomAnchor.constraint(equalTo: outer.bottomAnchor),
            ])
        }
        // From the bottom of the text (the layer's y = 0: the view isn't flipped) up.
        sweep.startPoint = CGPoint(x: 0.5, y: 0)
        sweep.endPoint = CGPoint(x: 0.5, y: 1)
        sweep.colors = [NSColor.black.cgColor, NSColor.black.cgColor, NSColor.clear.cgColor, NSColor.clear.cgColor]
        fillHolder.layer?.mask = sweep
        fitFont()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private func fitFont() {
        var size = Self.fullSize
        let natural = (text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: .semibold)]).width
        if natural > availableWidth, natural > 0 {
            size = max(Self.smallestSize, (size * availableWidth / natural).rounded(.down))
        }
        let font = NSFont.systemFont(ofSize: size, weight: .semibold)
        if base.font != font { base.font = font; fill.font = font }
    }

    override func layout() {
        super.layout()
        // The mask: opaque for the name's height, a soft edge, then clear for the name's height again. Sliding it up
        // fills the name in from the bottom.
        let height = bounds.height, edge = max(12, height * 0.6)
        let total = height * 2 + edge
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        sweep.frame = CGRect(x: 0, y: -(height + edge), width: bounds.width, height: total)
        if total > 0 {
            sweep.locations = [0, NSNumber(value: Double(height / total)), NSNumber(value: Double((height + edge) / total)), 1]
        }
        CATransaction.commit()
        if abs(height - sweptHeight) > 0.5 { sweptHeight = height; restart() }
    }

    private func restart() {
        sweep.removeAllAnimations()
        guard isFilling, sweptHeight > 0 else { return }
        let edge = max(12, sweptHeight * 0.6)
        let start = sweep.position.y
        let slide = CAKeyframeAnimation(keyPath: "position.y")
        slide.values = [start, start + sweptHeight + edge, start + sweptHeight + edge]
        slide.keyTimes = [0, 0.64, 1]
        slide.timingFunctions = [CAMediaTimingFunction(controlPoints: 0.45, 0, 0.35, 1), CAMediaTimingFunction(name: .linear)]
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [1, 1, 0, 0]
        fade.keyTimes = [0, 0.8, 0.96, 1]
        let round = CAAnimationGroup()
        round.animations = [slide, fade]
        round.duration = Self.cycle
        round.repeatCount = .infinity
        sweep.add(round, forKey: "fill")
    }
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
        layer?.cornerRadius = 15
        layer?.cornerCurve = .continuous
        appearance = NSAppearance(named: .vibrantDark)
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = .white
        label.alignment = .center
        label.maximumNumberOfLines = 3
        // A long message wraps; it never pushes the window wider (a window gives way to anything above priority 500).
        // Just below a window's own size (500): the message keeps its natural width when there's room, but never
        // pushes the window wider. Long ones wrap at the phone's width (see layout).
        label.setContentCompressionResistancePriority(.init(490), for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -7),
        ])
        alphaValue = 0
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// Long messages wrap at the widest the toast can be on the phone (the phone's width less the margins).
    var maxWidth: CGFloat = 300 {
        didSet {
            let wrap = max(80, maxWidth - 28)
            guard abs(label.preferredMaxLayoutWidth - wrap) > 0.5 else { return }
            label.preferredMaxLayoutWidth = wrap
            label.invalidateIntrinsicContentSize()
        }
    }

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
