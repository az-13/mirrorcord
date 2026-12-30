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
    /// Size of the iPhone stream in pixels; used to find the letterboxed video rectangle. The default is a modern
    /// 19.5:9 iPhone (390×844 pt @3×) so the window waits as a tall, round-cornered phone, like iPhone Mirroring,
    /// before a device sizes it.
    var videoSize = CGSize(width: 1170, height: 2532) { didSet { needsLayout = true } }
    var isLive = false {
        didSet {
            guard isLive != oldValue else { return }
            updateVideoLayers()
            needsLayout = true
            if isLive { reveal() } else { conceal() }
            onLiveChange?()
        }
    }
    var onLiveChange: (() -> Void)?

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
            statusBar.update(info: deviceInfo)
            guard let deviceInfo else { return }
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
    /// A still, blurred copy of the last decoded frame, shown over the live picture while the window is being resized
    /// or the phone is rotating, so the picture freezes instead of smearing (Apple's SnapshotBlurringView).
    private let freezeLayer = CALayer()
    private var isFrozen = false
    /// How blurred the frozen frame is, in view points.
    static let freezeBlurRadius: CGFloat = 18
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
    /// An accent typed on the Mac, waiting for its letter.
    private var deadKeys = DeadKeys()
    /// A trackpad pinch in progress: where it's centred (view points) and how far it has opened (1 = as it started).
    private var pinchCenter: CGPoint?
    private var pinchScale: CGFloat = 1
    /// A trackpad rotate in progress: where it's centred (view points) and the angle turned so far (radians).
    private var rotateCenter: CGPoint?
    private var rotateAngle: CGFloat = 0
    private var wheelTimer: Timer?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor   // black once the picture is live
        // The window's content view clips the phone to the rounded shape, so the picture layer itself no longer masks:
        // one clip instead of two (cheaper on a weak GPU) and no square corner where the toolbar strip overlays it.
        layer?.cornerCurve = .continuous
        previewLayer.videoGravity = .resizeAspect
        previewLayer.backgroundColor = NSColor.black.cgColor
        previewLayer.isHidden = true
        // Core Image filter support is turned on only for the reveal blur (reveal() turns it on, then off once sharp),
        // so steady-state playback uses the plain compositing path, not Core Image's always-offscreen one.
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

        // The frozen snapshot sits above the picture (and the touch dot) and below the glass overlay subview; the
        // window's content view clips it to the phone's rounded corners, exactly like the live picture.
        freezeLayer.isHidden = true
        freezeLayer.backgroundColor = NSColor.black.cgColor   // matches the letterbox bars under the picture
        freezeLayer.contentsGravity = .resizeAspect           // letterbox the still exactly as the live layers do
        freezeLayer.cornerCurve = .continuous
        layer?.addSublayer(freezeLayer)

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
        freezeLayer.frame = bounds
        CATransaction.commit()
        toastView.maxWidth = bounds.width - 24
        statusBar.setSpec(isLive ? spec : nil)
    }

    func showEmptyState(symbol: String, title: String, detail: String, button: (String, () -> Void)? = nil, busy: Bool = false) {
        overlay.show(.message(symbol: symbol, title: title.forDevice, detail: detail.forDevice, button: button, busy: busy))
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
        layerUsesCoreImageFilters = true   // on only while the reveal blur is live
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
                if !self.isFrozen { self.layerUsesCoreImageFilters = false }   // back to the plain path — unless a resize/rotation freeze still needs the CI path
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
        isFrozen = false
        freezeLayer.removeAllAnimations()
        freezeLayer.isHidden = true
        freezeLayer.contents = nil
        freezeLayer.filters = nil
        freezeLayer.opacity = 1
        CATransaction.commit()
        direct.layer.flushAndRemoveImage()   // or it would come back with the next device, before that one's first frame
        layerUsesCoreImageFilters = false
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

    // MARK: Privacy snapshot-blur (resize / rotation)

    /// Freeze the picture: show a still, blurred copy of the last decoded frame (`image`, from
    /// `ScreenCapture.snapshot()` / `WirelessSession.snapshot()`) over the live layers, so it can't smear while the
    /// window is dragged or the phone rotates. No-op with no picture or no frame yet.
    func freeze(using image: CGImage?) {
        guard isLive, let image else { return }
        isFrozen = true
        let clamp = CIFilter(name: "CIAffineClamp")!   // keeps the blur from darkening the edges
        clamp.setValue(NSAffineTransform(), forKey: "inputTransform")
        clamp.name = "clamp"
        let blur = CIFilter(name: "CIGaussianBlur")!
        blur.name = "blur"
        blur.setValue(Self.freezeBlurRadius * (window?.backingScaleFactor ?? 2), forKey: kCIInputRadiusKey)
        layerUsesCoreImageFilters = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        freezeLayer.removeAllAnimations()
        freezeLayer.contents = image
        freezeLayer.frame = bounds
        freezeLayer.filters = [clamp, blur]
        freezeLayer.opacity = 1
        freezeLayer.isHidden = false
        CATransaction.commit()
    }

    /// Let the live picture show again, crossfading the frozen frame out as the stream settles.
    func unfreeze() {
        guard isFrozen else { return }
        isFrozen = false
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            guard let self, !self.isFrozen else { return }   // a new freeze may have started during the fade
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.freezeLayer.isHidden = true
            self.freezeLayer.contents = nil
            self.freezeLayer.filters = nil
            CATransaction.commit()
            // Drop the offscreen Core Image path, unless the reveal blur is still using it.
            if self.pictureLayer.filters == nil { self.layerUsesCoreImageFilters = false }
        }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        fade.duration = 0.2
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        freezeLayer.opacity = 0
        freezeLayer.add(fade, forKey: "unfreeze")
        CATransaction.commit()
    }

    func toast(_ text: String) { toastView.show(text.forDevice) }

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
        finishAccent()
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
        finishAccent()
        let p = convert(event.locationInWindow, from: nil)
        guard isLive, let n = normalized(p) else { return }
        showDot(at: p)
        remote?.longPress(atNormalized: n, seconds: 0.8)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.hideDot() }
    }

    // MARK: Trackpad / wheel scroll = swipe

    /// A trackpad two-finger scroll becomes a live finger drag on the iPhone — and, the part that makes it feel real,
    /// macOS's momentum after you lift your fingers keeps that finger moving, so lists fling and settle the way they do
    /// on the phone instead of stopping dead. The finger goes down only once the scroll has really moved (so resting
    /// two fingers never taps), and lifts when the momentum ends.
    static let swipeStartPoints: CGFloat = 3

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
        if pinchCenter != nil || rotateCenter != nil { return }   // two fingers spreading is a pinch, two turning a rotate — not a scroll
        // Follow the fingers, whatever the Mac's "natural scrolling" setting (off = macOS reports it inverted).
        let sign: CGFloat = event.isDirectionInvertedFromDevice ? 1 : -1

        // macOS adds its own inertia after your fingers leave the trackpad. Don't pass it through: a real finger lifts
        // and the iPhone does its own fling and page-snap from how fast it was moving at release. Dragging the finger
        // on through macOS's (unbounded) momentum would haul it across whole pages. The finger is up — ignore it.
        if !event.momentumPhase.isEmpty { return }

        let p = convert(event.locationInWindow, from: nil)
        guard videoRect.width > 0, normalized(p) != nil || !scrollPath.isEmpty else { return }

        if event.hasPreciseScrollingDeltas, !event.phase.isEmpty {
            // Fingers on the trackpad.
            if event.phase.contains(.began) || event.phase.contains(.mayBegin) || scrollPath.isEmpty {
                liftScrollFinger()   // a gesture that lost focus mid-swipe mustn't leave a finger down
                beginScroll(at: p, timestamp: event.timestamp)
            }
            addScroll(dx: event.scrollingDeltaX * sign, dy: event.scrollingDeltaY * sign, timestamp: event.timestamp)
            putScrollFingerDownIfMoved()
            moveScrollFingerLive()
            if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
                // Lift at once, keeping the release speed, so the iPhone flings and snaps the way it does for a finger.
                endScrollGesture()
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

    /// Put the iPhone finger down (at the scroll's start) once it has really moved, so resting two fingers never taps.
    private func putScrollFingerDownIfMoved() {
        guard !scrollFingerDown, let start = scrollPath.first, let last = scrollPath.last,
              phonePoints(start, last) >= Self.swipeStartPoints else { return }
        scrollFingerDown = true
        remote?.liveTouch(.down, atNormalized: CGPoint(x: start.x, y: start.y))
    }

    private func moveScrollFingerLive() {
        guard scrollFingerDown, let last = scrollPath.last else { return }
        remote?.liveTouch(.move, atNormalized: CGPoint(x: last.x, y: last.y))
    }

    private func endScrollGesture() {
        // WebDriverAgent can't stream a finger, so it gets the whole swipe once it's over.
        if remote?.usesWDA == true, scrollPath.count >= 2, hypot(scrollOffset.x, scrollOffset.y) > 3 {
            remote?.mouseGestureEnded(.drag(path: RemoteControl.simplify(scrollPath)))
        }
        liftScrollFinger()
        scrollPath = []
        scrollOffset = .zero
    }

    // MARK: Trackpad pinch = two-finger pinch on the iPhone; smart zoom (two-finger double-tap) = double tap

    /// How far apart the two iPhone fingers start, as a share of the screen's width, and how much a trackpad pinch
    /// opens them: macOS reports a full pinch as roughly +1, which feels too small on a phone without a boost.
    static let pinchStartSpread: CGFloat = 0.2
    static let pinchBoost: CGFloat = 1.5
    /// How far each of the two rotate fingers sits from where the gesture is centred, as a share of the picture's
    /// width. ~0.18 of the width on each side gives iOS two clearly separate fingers to read a turn from.
    static let rotateRadius: CGFloat = 0.18

    override func magnify(with event: NSEvent) {
        guard isLive, let remote else { super.magnify(with: event); return }
        guard remote.canPinch else {
            // A pinch the active engine can't send: surface it (once, when the gesture begins) as a first-class
            // alert instead of silently doing nothing. `pinchUnavailable()` chooses alert vs. not-ready toast.
            if event.phase.contains(.began) { remote.pinchUnavailable() }
            super.magnify(with: event)
            return
        }
        direct.noteInput()
        let p = convert(event.locationInWindow, from: nil)
        if event.phase.contains(.began) || (pinchCenter == nil && event.phase.contains(.changed)) {
            guard normalized(p) != nil, rotateCenter == nil else { return }   // a rotate owns the two fingers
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

    // MARK: Trackpad rotate = two-finger rotate on the iPhone (two fingers orbiting the centre)

    /// A trackpad two-finger rotation becomes two fingers turning around the centre on the iPhone, through the same
    /// two-point Indigo path as a pinch, so Maps, photos and other rotatable views turn. Like `magnify`, it runs only
    /// on the native engine (`canPinch`) and is mutually exclusive with a pinch and a scroll.
    override func rotate(with event: NSEvent) {
        guard isLive, let remote, remote.canPinch else { super.rotate(with: event); return }
        direct.noteInput()
        let p = convert(event.locationInWindow, from: nil)
        if event.phase.contains(.began) || (rotateCenter == nil && event.phase.contains(.changed)) {
            guard normalized(p) != nil, pinchCenter == nil else { return }   // a pinch owns the two fingers
            liftScrollFinger()
            scrollPath = []
            rotateCenter = p
            rotateAngle = 0
            let (a, b) = rotateFingers()
            remote.livePinch(.down, a, b)
        }
        guard rotateCenter != nil else { return }
        // AppKit reports each event's turn in degrees (counter-clockwise positive). The view is flipped (y grows
        // downward, like iOS), so negate to turn the fingers the way the trackpad turns.
        rotateAngle -= CGFloat(event.rotation) * .pi / 180
        let (a, b) = rotateFingers()
        if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
            remote.livePinch(.up, a, b)
            rotateCenter = nil
        } else {
            remote.livePinch(.move, a, b)
        }
    }

    /// The two iPhone fingers for the rotate as it stands: opposite each other across where it started, at a fixed
    /// radius, turned by the angle so far. (A pinch changes the spread; a rotate only the angle.)
    private func rotateFingers() -> (CGPoint, CGPoint) {
        let center = rotateCenter ?? .zero
        let radius = videoRect.width * Self.rotateRadius
        let dx = cos(rotateAngle) * radius, dy = sin(rotateAngle) * radius
        let a = normalized(CGPoint(x: center.x - dx, y: center.y - dy), clamp: true) ?? .zero
        let b = normalized(CGPoint(x: center.x + dx, y: center.y + dy), clamp: true) ?? .zero
        return (a, b)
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
            finishAccent()
            super.keyDown(with: event); return
        }
        if [36, 76, 48, 117, 123, 124, 125, 126].contains(event.keyCode) { finishAccent() }   // Return, Tab, ⌦, arrows
        switch event.keyCode {
        case 51 where deadKeys.isPending: break   // takes back the accent, not the letter before it
        case 51: remote.key(.backspace)
        case 117: remote.key(.forwardDelete)
        case 36, 76: remote.key(.enter)
        case 48: remote.key(.tab)
        case 53: remote.key(.escape)
        case 123: remote.key(.left)
        case 124: remote.key(.right)
        case 125: remote.key(.down)
        case 126: remote.key(.up)
        case 102, 104, 110: break   // 英数, かな and a PC keyboard's Menu key type nothing
        default:
            let chars = event.characters ?? ""
            // Skip function keys (F1, Home, etc. arrive as private-use characters) and control codes.
            if chars.unicodeScalars.contains(where: { (0xF700...0xF8FF).contains($0.value) || $0.value < 0x20 || $0.value == 0x7F }) { break }
            if let typed = deadKeys.type(keyCode: event.keyCode, characters: chars,
                                         modifiers: event.modifierFlags, isRepeat: event.isARepeat) {
                if !typed.isEmpty { remote.key(.exact(typed)) }
                return
            }
            guard !chars.isEmpty else { return }
            // Send the physical key and let the iPhone apply its own keyboard layout, so £, @, " and the rest come out
            // right on a non-US Mac keyboard. Option-made characters (€, # on a UK keyboard…) go as they are. What's left
            // is the number pad.
            guard !event.modifierFlags.contains(.option) else { remote.key(.exact(chars)); return }
            guard let usage = VirtualKeyboard.usage(forKeyCode: event.keyCode) else { remote.key(.text(chars)); return }
            var shift = event.modifierFlags.contains(.shift)
            if event.modifierFlags.contains(.capsLock), chars != event.characters(byApplyingModifiers: shift ? .shift : []) {
                // The iPhone doesn't know the Mac's Caps Lock is on. Shift usually makes the same character, but not on
                // the French é key (a digit) or a Hebrew keyboard (where Caps Lock types Latin letters).
                guard event.characters(byApplyingModifiers: shift ? [] : .shift) == chars else { remote.key(.exact(chars)); return }
                shift.toggle()
            }
            remote.key(.keyStroke(text: chars, usage: usage, shift: shift))
            return
        }
        deadKeys.clear()
    }

    /// Shortcuts from the menus (⌘V, ⌘1…) don't reach keyDown.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.contains(.command) { finishAccent() }
        return super.performKeyEquivalent(with: event)
    }

    override func resignFirstResponder() -> Bool {
        finishAccent()
        return super.resignFirstResponder()
    }

    /// Something other than its letter follows an accent: it's typed by itself, before that.
    func finishAccent() {
        let text = deadKeys.finish()
        if isLive, !text.isEmpty { remote?.key(.exact(text)) }
    }

    /// Edit > Paste (⌘V) pastes the Mac's text on the iPhone.
    @objc func paste(_ sender: Any?) {
        finishAccent()
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else { return }
        remote?.paste(text)
    }

    override func validateProposedFirstResponder(_ responder: NSResponder, for event: NSEvent?) -> Bool { true }
}

// MARK: - Character Viewer / Emoji & Symbols

/// Minimal text-input client so the macOS Character Viewer (Edit ▸ Emoji & Symbols) can insert a chosen glyph. The
/// inserted string goes to the iPhone as it is (.exact: via its pasteboard + ⌘V). Mirrorcord does not implement
/// RTI/marked-text, so composition is a no-op; this is the pasteboard workaround.
extension MirrorView: NSTextInputClient {
    func insertText(_ string: Any, replacementRange: NSRange) {
        let text = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        guard isLive, let remote, !text.isEmpty else { return }
        finishAccent()
        remote.key(.exact(text))
    }
    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {}
    func unmarkText() {}
    func selectedRange() -> NSRange { NSRange(location: NSNotFound, length: 0) }
    func markedRange() -> NSRange { NSRange(location: NSNotFound, length: 0) }
    func hasMarkedText() -> Bool { false }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let window else { return .zero }
        return window.convertToScreen(convert(bounds, to: nil))
    }
    func characterIndex(for point: NSPoint) -> Int { NSNotFound }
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
            // Two changes in a row can end in either order.
            if self?.shown == key { self?.apply(new) }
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

extension MirrorView: NSMenuItemValidation {
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(paste(_:)) { item.title = "Paste to iPhone".forDevice }
        return true
    }
}
