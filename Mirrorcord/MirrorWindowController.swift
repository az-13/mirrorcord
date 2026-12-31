import AppKit
import AVFoundation
import UniformTypeIdentifiers

/// The one window, shaped like the phone: the live screen with the phone's rounded corners, and below it a bar
/// (Home Screen, App Switcher and iPhone Size) that shows while the pointer is over the window. The window's own
/// close/minimize/zoom buttons stay at the top, so the phone's status bar reads clear above the picture — unlike
/// iPhone Mirroring, whose controls all sit along the top. While there's no picture, frosted glass with
/// "Connecting to…" or a short message fills the phone.
@MainActor
final class MirrorWindowController: NSWindowController, NSWindowDelegate {
    /// The bar above the phone, where the window's close, minimize and zoom buttons sit.
    static let barHeight: CGFloat = 32
    /// Room above the phone for the bar (its height and a small gap). Clear while the bar is hidden.
    static let stripHeight: CGFloat = 38
    /// The floating control island: lifted this far off the window's bottom edge, its glass inset this much around the
    /// buttons, with continuously-rounded (squircle) corners of this radius — so it covers a sliver of the picture
    /// instead of the whole width, and the phone's bottom row stays clear and tappable.
    static let barBottomMargin: CGFloat = 8
    static let barHPadding: CGFloat = 12
    static let barCornerRadius: CGFloat = 12
    /// iPhone Mirroring's chrome timing: one symmetric 0.28 s fade, and the bar lingers 2 s after you stop before it
    /// hides (0 would mean never hide — the Always Show Toolbar path).
    static let chromeFade: CFTimeInterval = 0.28
    static let chromeRevealDuration: TimeInterval = 1.0

    let capture = ScreenCapture()
    let remote = RemoteControl()
    /// The picture over Wi-Fi, while the cable is out.
    let wireless = WirelessSession()
    private let mirror = MirrorView()
    /// Behind the bar: the dark glass of the window's frame, shown with the bar.
    private let chrome = NSVisualEffectView()
    /// A twin frosted squircle tucked into the top-left behind the window buttons, so the controls read as a matching
    /// pair of islands (this and the bottom bar) rather than bare dots on the picture. Fades with the bar.
    private let topChrome = NSVisualEffectView()
    /// Makes the top of an iPad's picture touch the iPad instead of moving the window (see updateTopTouches).
    private let topTouches = TopTouchStrip()
    private let bar = PhoneBar()
    /// Only there when control needs attention (off, connecting, failed): nothing shows when all is well.
    private var controlButton: BarButton!
    private var sizeButton: BarButton!
    private var phoneButtons: [BarButton] = []
    private var barShown = true
    private var pointerInside = false
    private var hideBarWork: DispatchWorkItem?
    private var moreMenuOpen = false
    /// Takes iOS's screen-sharing bar out of the Wi-Fi picture (see SharingBarRemover).
    private let sharingBarRemover = SharingBarRemover()
    private var displayObservation: NSKeyValueObservation?
    private let installer = HelperInstaller()
    private let deviceInfo = DeviceInfoMonitor()
    private var dateTimer: Timer?
    private var liveName: String?

    /// Where the picture comes from right now.
    enum Source { case none, cable, wifi }
    private(set) var source = Source.none

    /// Cable or Wi-Fi, as picked when Mirrorcord opened (or since, in the Device menu). nil until then: nothing
    /// connects before the choice.
    private(set) var connection: Connection?
    /// The last Wi-Fi state, for the messages.
    private var wifiState = WirelessSession.State.off
    /// With Wi-Fi chosen, what the cable shows: the iPhone is needed there once, to meet this Mac, for Developer Mode,
    /// and to have its Wi-Fi switch turned on.
    private enum CableNews: Equatable {
        case nothing, untrusted, tooOld(PhoneSystem, udid: String), needsDeveloperMode
        case needsWiFiSwitch(udid: String, name: String), ready
    }
    private var cableNews = CableNews.nothing
    private var cableWatch: Task<Void, Never>?
    /// The phone on the cable that has been looked at (normalized UDID): once per plug-in.
    private var cableChecked: String?
    private var cableCheckedAt = Date.distantPast
    /// The phone whose hidden Developer Mode switch Mirrorcord has made appear in Settings (normalized UDID).
    private var developerModeRevealed: String?
    /// The phone whose Developer Mode is being turned on, which restarts it (normalized UDID).
    private var restartingPhone: (udid: String, lastSeen: Date)?
    /// Devices on the cable that needn't be asked again until they're unplugged (normalized UDIDs): too old for Wi-Fi...
    private var cableTooOld: [String: PhoneSystem] = [:]
    /// ...or only charging next to the phone that's being set up.
    private var cableBystanders: Set<String> = []
    /// Wi-Fi was just turned on for the phone: say it can be unplugged once the picture is up.
    private var wifiJustSetUp = false
    /// The last iPhone seen on the cable: the one to look for on Wi-Fi. (Its UDID as usbmuxd spells it, its name.)
    private var knownPhone: (udid: String, name: String)? {
        get {
            guard let udid = UserDefaults.standard.string(forKey: "wifiPhoneUDID") else { return nil }
            return (udid, UserDefaults.standard.string(forKey: "wifiPhoneName") ?? "your iPhone")
        }
        set {
            UserDefaults.standard.set(newValue?.udid, forKey: "wifiPhoneUDID")
            UserDefaults.standard.set(newValue?.name, forKey: "wifiPhoneName")
        }
    }

    private(set) var keepOnTop = UserDefaults.standard.bool(forKey: "keepOnTop") {
        didSet { UserDefaults.standard.set(keepOnTop, forKey: "keepOnTop"); applyKeepOnTop() }
    }
    private(set) var controlEnabled = UserDefaults.standard.object(forKey: "controlEnabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(controlEnabled, forKey: "controlEnabled") }
    }
    /// iPhone Mirroring's "Always Show Toolbar": the bar stays up instead of showing only under the pointer.
    private(set) var alwaysShowToolbar = UserDefaults.standard.bool(forKey: "alwaysShowToolbar") {
        didSet { UserDefaults.standard.set(alwaysShowToolbar, forKey: "alwaysShowToolbar") }
    }
    var soundMuted = UserDefaults.standard.bool(forKey: "soundMuted") {
        didSet { UserDefaults.standard.set(soundMuted, forKey: "soundMuted"); capture.soundVolume = soundMuted ? 0 : 1 }
    }

    private var captureStarted = false

    /// Nothing connects until `use(_:)`: the choice of cable or Wi-Fi comes first.
    init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 779),   // a tall modern-iPhone placeholder until the picture sizes it
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = "Mirrorcord"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        // Clear, so only the phone (and the bar, while it shows) is drawn: the window takes the phone's shape, and
        // its shadow follows it.
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        // No forced dark appearance: the window follows the Mac's light/dark setting, so the overlay toolbar's
        // .titlebar glass (see buildContent) becomes appearance-adaptive and the iPhone's status bar reads through it,
        // the way iPhone Mirroring's does. The dark look is scoped to the cards, which each set their own appearance
        // (EmptyStateView via applyTextStyle, ConnectionChooser/OfferSheet, the frosted backdrop, and the toast).
        window.acceptsMouseMovedEvents = true   // so PhoneWindowRoot's tracking area can reset the idle auto-hide on movement
        window.contentView = PhoneWindowRoot()
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 240, height: 240)
        window.collectionBehavior = [.fullScreenAuxiliary]
        super.init(window: window)
        window.delegate = self
        buildContent()
        sizeWindow(keepLongSide: nil)
        window.centerOnBuiltInScreen()
        window.setFrameAutosaveName("MirrorcordMain")
        sizeWindow(keepLongSide: nil, animate: false)   // the saved frame keeps its place; the shape is the phone's
        setBar(visible: alwaysShowToolbar, animated: false)
        applyKeepOnTop()
        wire()
    }

    /// Starts the cable's picture (macOS asks for Camera and Microphone access the first time). Safe to call again.
    private func startCapture() {
        guard !captureStarted else { return }
        captureStarted = true
        capture.start()
    }

    /// One line about the connection, for the welcome screen.
    var connectionSummary: (String, NSColor) {
        if connection == .wifi {
            if source == .wifi, liveName != nil { return ("\(modelName) is connected over Wi-Fi", .systemGreen) }
            switch cableNews {
            case .untrusted: return ("Unlock your iPhone and tap Trust if it asks", .systemYellow)
            case .tooOld(let system, _): return ("This \(system.device) has \(system.name), and Wi-Fi needs 27 or later. Go back and pick Cable, or plug in another one", .systemRed)
            case .needsDeveloperMode: return ("Found your \(modelName). Now turn on its Developer Mode", .systemYellow)
            case .needsWiFiSwitch: return ("Found your \(modelName). You'll turn on its Wi-Fi in a moment", .systemGreen)
            case .nothing, .ready: break
            }
            guard knownPhone != nil else { return ("Waiting for your iPhone on the cable…", .systemOrange) }
            switch wifiState {
            case .notFound: return ("Can't find your \(modelName) on Wi-Fi yet. Still looking…", .systemOrange)
            case .needsCable: return ("Plug your \(modelName) in with the cable once", .systemOrange)
            case .failed(_, let message): return (message, .systemRed)
            case .connecting: return ("Connecting to \(modelName) over Wi-Fi…", .systemYellow)
            default: return ("Looking for your \(modelName) on Wi-Fi…", .systemYellow)
            }
        }
        guard captureStarted else { return ("Getting ready…", .systemYellow) }
        switch capture.state {
        case .askingPermission: return ("Click OK when macOS asks for Camera and Microphone access", .systemYellow)
        case .permissionDenied: return ("Camera access is off: turn it on in System Settings > Privacy & Security > Camera", .systemRed)
        case .waitingForDevice: return ("Waiting for your iPhone…", .systemOrange)
        case .waitingForFrames: return ("Connecting to \(modelName)…", .systemYellow)
        case .live: return ("\(modelName) is connected", .systemGreen)
        case .failed(let message): return ("Couldn't show the iPhone: \(message)", .systemRed)
        }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    // MARK: Layout

    private func buildContent() {
        guard let content = window?.contentView as? PhoneWindowRoot else { return }
        content.wantsLayer = true
        // The whole window is one continuously-rounded shape, and the content view clips the phone AND the toolbar
        // strip to it. That way the short glass strip can't leave a square corner poking past the window's rounding
        // (a 28pt strip can't round itself to a 40pt radius), and the picture is clipped just once.
        content.layer?.masksToBounds = false   // the phone rounds itself, the bar sits above it
        content.onHover = { [weak self] inside in self?.pointer(inside: inside) }
        content.onMove = { [weak self] in self?.pointerMoved() }

        // The phone fills the whole window (full-bleed); the toolbar glass and buttons overlay the BOTTOM on hover,
        // so the iPhone's own status bar is left clear at the top (differently from iPhone Mirroring's top toolbar).
        // The phone goes in first, at the back; the toolbar glass and buttons sit on top of it.
        mirror.translatesAutoresizingMaskIntoConstraints = false
        mirror.remote = remote
        mirror.previewLayer.session = capture.session
        mirror.layer?.masksToBounds = true
        mirror.layer?.cornerCurve = .continuous
        content.addSubview(mirror)

        // A translucent, continuously-rounded glass island that frosts the picture behind the toolbar buttons (like
        // Apple's Material), floated up off the bottom edge and only as wide as the buttons — so it covers a sliver of
        // the picture instead of the whole width, leaving the phone's bottom row clear and tappable. It fades in and out
        // with the toolbar. The material is the lighter, more see-through .titlebar rather than the heavy near-opaque
        // .hudWindow, so what's behind it still reads through, the way iPhone Mirroring's light titlebar stays legible.
        chrome.blendingMode = .behindWindow   // nothing of the phone is behind the bar now, only the desktop
        chrome.material = .titlebar
        chrome.state = .active
        chrome.wantsLayer = true
        // Its own continuously-rounded (squircle) corners: the island floats clear of the window edges now, so the
        // content view's rounding no longer shapes it. A faint rim seals the glass against the picture behind it.
        chrome.layer?.cornerRadius = Self.barCornerRadius
        chrome.layer?.cornerCurve = .continuous
        chrome.layer?.masksToBounds = true
        chrome.layer?.borderWidth = 0.5
        chrome.layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
        chrome.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(chrome)

        topTouches.isHidden = true
        mirror.onLiveChange = { [weak self] in self?.updateTopTouches() }
        topTouches.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(topTouches)

        // The matching top-left island, behind the traffic lights: same frosted glass and squircle corners, its own
        // top-left corner following the window's rounded corner (the content view clips it), the others squircle.
        topChrome.blendingMode = .withinWindow
        topChrome.material = .titlebar
        topChrome.state = .active
        topChrome.wantsLayer = true
        topChrome.layer?.cornerRadius = Self.barCornerRadius
        topChrome.layer?.cornerCurve = .continuous
        topChrome.layer?.masksToBounds = true
        topChrome.layer?.borderWidth = 0.5
        topChrome.layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor

        // The toolbar is exactly these, centred along the bottom bar: Home, App Switcher, and iPhone Size. Everything
        // else Mirrorcord keeps in the menu bar. (Its own SF Symbols where this macOS has them.)
        let home = BarButton(["app.grid.3x3", "square.grid.3x3"], "Home Screen (⌘1)", target: self, action: #selector(pressHome))
        let switcher = BarButton(["iphone.app.switcher", "square.on.square"], "App Switcher (⌘2)", target: self,
                                 action: #selector(openAppSwitcher))
        let fit = BarButton(["rectangle.portrait.arrowtriangle.2.inward", "arrow.up.left.and.arrow.down.right"],
                            "iPhone Size (⌘9)", target: self, action: #selector(iPhoneSize))
        phoneButtons = [home, switcher]
        controlButton = BarButton("hand.tap", "Control iPhone (⌘K)", target: self, action: #selector(toggleControl))
        // One centred row inside the floating island: Home, App Switcher, iPhone Size. The control button is the last
        // item but stays collapsed out of the stack while control just works (like Apple showing nothing), so the
        // everyday island reads as just the three — and the glass hugs whatever is showing.
        sizeButton = fit
        let controls = NSStackView(views: [home, switcher, fit, controlButton])
        controls.orientation = .horizontal
        controls.spacing = 9   // iPhone Mirroring's toolbar item spacing
        controls.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(controls)
        bar.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(bar)

        NSLayoutConstraint.activate([
            // The phone fills the whole window.
            mirror.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            mirror.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            mirror.topAnchor.constraint(equalTo: content.topAnchor, constant: Self.stripHeight),
            mirror.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            // A compact control island: centred along the bottom, floated up off the edge, the glass hugging the
            // buttons so it covers a sliver of the picture instead of the whole width (the phone's bottom row stays
            // clear and tappable). The phone's own status bar stays clear up top, as before.
            // The full width of the phone, above it, with the window's buttons at its left end.
            bar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            bar.topAnchor.constraint(equalTo: content.topAnchor),
            bar.heightAnchor.constraint(equalToConstant: Self.barHeight),
            controls.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            controls.leadingAnchor.constraint(greaterThanOrEqualTo: bar.leadingAnchor, constant: 80),
            controls.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -Self.barHPadding),
            // The glass island sits exactly behind the buttons.
            chrome.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
            chrome.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            chrome.topAnchor.constraint(equalTo: bar.topAnchor),
            chrome.bottomAnchor.constraint(equalTo: bar.bottomAnchor),
            // Over the top of the picture, which starts below the bar now.
            topTouches.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            topTouches.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            topTouches.topAnchor.constraint(equalTo: mirror.topAnchor),
            topTouches.heightAnchor.constraint(equalToConstant: 60),
        ])
        refreshControlUI()
        layoutTrafficLights()
    }

    // MARK: The bar

    /// The pointer came over the window (show the bar) or left it. Either way the bar fades out after a short idle:
    /// iPhone Mirroring keeps the iPhone's own clock and battery clear by hiding the toolbar ~2s after the last
    /// pointer activity, even while the pointer is still inside the window — not only when it leaves.
    private func pointer(inside: Bool) {
        pointerInside = inside
        if alwaysShowToolbar || (inside && pointerFromTop < Self.stripHeight + 26) { setBar(visible: true, animated: true) }
        scheduleHide()
    }

    /// How far the pointer is below the window's top edge. The bar shows near the top only.
    private var pointerFromTop: CGFloat {
        guard let window, let content = window.contentView else { return .greatestFiniteMagnitude }
        let point = content.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        return content.isFlipped ? point.y : content.bounds.height - point.y
    }

    /// The pointer moved inside the window: show the bar and restart the idle countdown, so the moment you stop
    /// moving, the bar fades and the status bar reads through again.
    private func pointerMoved() {
        guard pointerInside else { return }
        if alwaysShowToolbar || pointerFromTop < Self.stripHeight + 26 {
            setBar(visible: true, animated: true)
            scheduleHide()
        }   // elsewhere the countdown that is already running hides the bar
    }

    /// (Re)arms the idle auto-hide: fades the bar out chromeRevealDuration after the last activity, inside or not.
    /// Always Show Toolbar (the user's pin) never hides.
    private func scheduleHide() {
        hideBarWork?.cancel()
        guard !alwaysShowToolbar else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.moreMenuOpen, !self.alwaysShowToolbar else { return }
            if self.pointerInside, self.pointerFromTop < Self.stripHeight { self.scheduleHide(); return }   // still on it
            self.setBar(visible: false, animated: true)
        }
        hideBarWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.chromeRevealDuration, execute: work)
    }

    private func setBar(visible: Bool, animated: Bool) {
        guard let window, visible != barShown || !animated else { return }
        barShown = visible
        let lights = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap { window.standardWindowButton($0) }
        let alpha: CGFloat = visible ? 1 : 0
        if visible { lights.forEach { $0.isHidden = false }; bar.isHidden = false; chrome.isHidden = false; topChrome.isHidden = false; layoutTrafficLights() }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = animated ? Self.chromeFade : 0
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            bar.animator().alphaValue = alpha
            chrome.animator().alphaValue = alpha
            topChrome.animator().alphaValue = alpha
            lights.forEach { $0.animator().alphaValue = alpha }
        }, completionHandler: { [weak self] in
            guard let self, let window = self.window else { return }
            if !self.barShown {
                // Hidden, not just clear: nothing invisible takes clicks above the phone.
                lights.forEach { $0.isHidden = true }
                self.bar.isHidden = true
                self.chrome.isHidden = true
                self.topChrome.isHidden = true
            }
            window.invalidateShadow()
        })
    }

    /// Volume, lock, screenshot, keep on top, control and the connection: everything that isn't on the bar itself.
    @objc private func showMoreMenu(_ sender: NSButton) {
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector, _ key: String = "", _ mods: NSEvent.ModifierFlags = [.command],
                 on: Bool = false) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = mods
            item.target = self
            item.state = on ? .on : .off
            menu.addItem(item)
        }
        let up = String(Character(UnicodeScalar(NSUpArrowFunctionKey)!))
        let down = String(Character(UnicodeScalar(NSDownArrowFunctionKey)!))
        add("Spotlight", #selector(openSpotlight), "3")
        add("Control Center", #selector(openControlCenter), "4")
        menu.addItem(.separator())
        add("Volume Up", #selector(volumeUp), up)
        add("Volume Down", #selector(volumeDown), down)
        add("Lock", #selector(lockPhone), "l")
        menu.addItem(.separator())
        add("Save Screenshot to Desktop", #selector(saveScreenshot), "s")
        add("Keep on Top", #selector(toggleKeepOnTop), "t", [.command, .option], on: keepOnTop)
        add("Control iPhone", #selector(toggleControl), "k", on: remote.state != .off)
        menu.addItem(.separator())
        add("Connect With Cable", #selector(connectWithCable), on: connection == .cable)
        add("Connect Over Wi-Fi", #selector(connectOverWiFi), on: connection == .wifi)
        if connection == .wifi {
            add("Pause AirDrop Radio on Wi-Fi", #selector(toggleAirDropPause), on: AirDropRadio.shared.isWanted)
        }
        moreMenuOpen = true
        // Just below the button, like a pull-down.
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.isFlipped ? sender.bounds.maxY + 4 : -4), in: sender)
        moreMenuOpen = false
        if !pointerInside { pointer(inside: false) }
    }

    /// The phone's model, the way iPhone Mirroring names it while it connects ("iPhone 16 Plus"), rather than the
    /// name it was given: from the phone now, or the last one seen (before it has said which it is), else "iPhone".
    static let lastProductTypeKey = "lastProductType"
    /// The last device on the cable, as macOS calls its screen, and its model.
    private static let lastScreenKey = "lastScreen", lastScreenTypeKey = "lastScreenType"
    private var modelName: String {
        if mirror.deviceInfo?.productType == nil, connection == .cable, let screen = capture.screenDevice,
           let last = UserDefaults.standard.string(forKey: Self.lastScreenKey) {
            // Another one than last time, and it hasn't said yet which it is.
            guard last == screen.uniqueID else { return screen.isLong ? "iPhone" : "iPhone or iPad" }
            if let name = DeviceSpec.modelName(productType: UserDefaults.standard.string(forKey: Self.lastScreenTypeKey)) { return name }
        }
        let type = mirror.deviceInfo?.productType ?? UserDefaults.standard.string(forKey: Self.lastProductTypeKey)
        return DeviceSpec.modelName(productType: type) ?? "iPhone"
    }

    /// The phone's rounded corners, matched to the model and the window's size.
    private func updateCorners() {
        let b = mirror.bounds
        let short = min(b.width, b.height) > 0 ? min(b.width, b.height) : (window?.frame.width ?? 360)
        let radius = mirror.spec.windowCornerRadius(forShortSide: short)
        guard abs(radius - mirror.cornerRadius) > 0.25 else { return }
        mirror.cornerRadius = radius           // the phone alone is rounded
        layoutTrafficLights()                  // the bigger the corner, the further in the lights sit to clear it
        window?.invalidateShadow()
    }

    /// Resizes the window so the phone fills it exactly. When the phone rotates, the long side is kept.
    private func sizeWindow(keepLongSide: CGFloat?, animate: Bool = true) {
        let video = mirror.videoSize
        guard let window, video.width > 0, video.height > 0 else { return }
        // Lock the window to the phone's exact aspect, so dragging a corner can never leave it a wrong shape that
        // letterboxes the picture — black bars that, over a dark app, read as a stretched, too-wide window. iPhone
        // Mirroring's window is aspect-locked the same way.
        // No contentAspectRatio, because the strip above adds a fixed height; windowWillResize keeps the shape.
        let screen = (window.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        // iPhone Mirroring leaves only ~8 pt of breathing room per side, and a little more up top for the toolbar.
        let maxW = screen.width - 16, maxH = screen.height - 8 - Self.stripHeight
        let portrait = video.height >= video.width
        // Without a size to keep, the phone keeps its present height (or gets a comfortable one: ~0.75 of the screen).
        let present = max(window.frame.width, window.frame.height - Self.stripHeight)
        var long = keepLongSide ?? (present > 240 ? present : (portrait ? screen.height * 0.75 : screen.width * 0.6))
        var w: CGFloat, h: CGFloat
        if portrait { h = long; w = long * video.width / video.height } else { w = long; h = long * video.height / video.width }
        if w > maxW { let k = maxW / w; w *= k; h *= k }
        if h > maxH { let k = maxH / h; w *= k; h *= k }
        long = max(w, h)
        // The phone fills the whole window (full-size content view); the toolbar overlays its top, adding no height.
        var frame = NSRect(x: 0, y: 0, width: w.rounded(), height: (h + Self.stripHeight).rounded())
        let old = window.frame
        frame.origin = NSPoint(x: old.midX - frame.width / 2, y: old.maxY - frame.height)   // keep top edge in place
        frame.origin.x = min(max(frame.origin.x, screen.minX), screen.maxX - frame.width)
        frame.origin.y = min(max(frame.origin.y, screen.minY), screen.maxY - frame.height)
        if frame != old { window.setFrame(frame, display: true, animate: animate && window.isVisible) }
        window.contentView?.layoutSubtreeIfNeeded()
        updateCorners()
    }

    /// Positions the three traffic lights for Mirrorcord's exaggerated rounded corner. AppKit's default inset leaves
    /// the close (red) dot inside the rounded-away corner, poking over the desktop. Here they are centred in a top
    /// strip the height of the bottom toolbar, and inset far enough that the leftmost circle clears the corner arc —
    /// the inset grows with the live corner radius. Called whenever the lights, the corner, or the window size change,
    /// since AppKit re-lays them out.
    private func layoutTrafficLights() {
        guard let window else { return }
        let buttons = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap { window.standardWindowButton($0) }
        guard buttons.count == 3 else { return }
        let cy = Self.barHeight / 2        // vertical centre of the bar
        let closeCenterX: CGFloat = 20     // the bar's own small corners, not the phone's big ones
        // Position within the buttons' OWN host view (the titlebar view, not the full window): its coords are y-up with
        // the top edge at its bounds height. Using window.frame.height here would throw the lights hundreds of points
        // above the strip, off the window.
        let top = buttons[0].superview?.bounds.height ?? window.frame.height
        for (i, button) in buttons.enumerated() {
            let f = button.frame
            let centerX = closeCenterX + CGFloat(i) * 20           // 20pt between centres, like a standard window
            button.setFrameOrigin(NSPoint(x: (centerX - f.width / 2).rounded(), y: (top - cy - f.height / 2).rounded()))
        }
    }

    func windowDidResize(_ notification: Notification) { updateCorners(); layoutTrafficLights() }

    /// A live (user-drag) window resize is starting: freeze the picture to a blurred still of the last frame, so it
    /// doesn't smear while the edge is dragged. Programmatic resizes (sizeWindow -> setFrame) don't fire this.
    func windowWillStartLiveResize(_ notification: Notification) {
        mirror.freeze(using: source == .wifi ? wireless.snapshot() : capture.snapshot())
    }

    /// The live resize finished: let the live picture back in.
    func windowDidEndLiveResize(_ notification: Notification) {
        mirror.unfreeze()
    }

    // MARK: Drawing only what can be seen

    func windowDidChangeOcclusionState(_ notification: Notification) { updateDrawing() }
    func windowDidBecomeKey(_ notification: Notification) { updateDrawing() }
    func windowDidResignKey(_ notification: Notification) { mirror.finishAccent(); updateDrawing() }

    /// Hidden, minimized or covered: draw nothing. Visible behind another app: draw at most 30 fps.
    private func updateDrawing() {
        guard let window else { return }
        mirror.direct.setWindow(visible: window.occlusionState.contains(.visible), focused: window.isKeyWindow)
    }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        let video = mirror.videoSize
        guard video.width > 0 else { return frameSize }
        return NSSize(width: frameSize.width, height: (frameSize.width * video.height / video.width + Self.stripHeight).rounded())
    }

    // MARK: Wiring

    private func wire() {
        capture.soundVolume = soundMuted ? 0 : 1
        capture.onStateChange = { [weak self] state in self?.captureStateChanged(state) }
        capture.onVideoSizeChange = { [weak self] size in self?.videoSizeChanged(size) }
        deviceInfo.onUpdate = { [weak self] info in
            if let type = info?.productType {
                UserDefaults.standard.set(type, forKey: Self.lastProductTypeKey)
                if let self, self.source == .cable, let screen = self.capture.deviceUniqueID {
                    UserDefaults.standard.set(screen, forKey: Self.lastScreenKey)
                    UserDefaults.standard.set(type, forKey: Self.lastScreenTypeKey)
                }
            }
            if let version = info?.productVersion { UserDefaults.standard.set(version, forKey: PhoneWallpaper.versionKey) }
            self?.mirror.deviceInfo = info
            self?.updateTitle()
            self?.updateCorners()   // the model decides how round the corners are
            self?.refreshControlUI()   // and whether it's called an iPad
        }
        let probe = remote.probe
        capture.onFrame = { time, buffer in probe.frame(at: time, buffer: buffer) }
        let direct = mirror.direct
        let statusBar = mirror.statusBar
        capture.onSampleBuffer = { sampleBuffer in
            guard direct.wantsFrame() else { return }   // window hidden, or behind another app and this frame is extra
            statusBar.paint(sampleBuffer)   // the real time and battery go into the frame before it's shown
            direct.enqueue(sampleBuffer)
        }
        UserDefaults.standard.register(defaults: ["directDisplay": true])   // measured: shown ~12 ms after arrival
        mirror.usesDirectDisplay = UserDefaults.standard.directDisplay
        let mirrorView = mirror
        displayObservation = UserDefaults.standard.observe(\.directDisplay, options: [.new]) { _, _ in
            DispatchQueue.main.async { mirrorView.usesDirectDisplay = UserDefaults.standard.directDisplay }
        }
        // Wi-Fi: the same drawing path as the cable's direct display. The phone shows its real status bar over Wi-Fi,
        // so nothing is painted into these frames.
        wireless.wantsFrame = { direct.wantsFrame() }
        let sharingBar = sharingBarRemover
        wireless.onSampleBuffer = { sampleBuffer in
            sharingBar.clean(sampleBuffer)   // iOS's blue-purple "screen shared" status bar, gone
            direct.enqueue(sampleBuffer)
        }
        wireless.onFrame = { time, buffer in probe.frame(at: time, buffer: buffer) }
        wireless.onVideoSizeChange = { [weak self] size in
            guard let self, self.source == .wifi || self.wireless.isRunning else { return }
            self.videoSizeChanged(size)
        }
        wireless.onStateChange = { [weak self] state in self?.wirelessStateChanged(state) }
        wireless.onDeviceChange = { [weak self] _ in self?.remote.wirelessDeviceChanged() }
        wireless.onStatus = { [weak self] text in self?.mirror.toast(text) }
        let session = wireless
        remote.wirelessDevice = { session.device }
        deviceInfo.wirelessLockdown = { session.openLockdown() }
        remote.onStateChange = { [weak self] _ in self?.refreshControlUI() }
        remote.onHelperMissing = { [weak self] in self?.offerHelperSetup() }
        installer.onFinish = { [weak self] ok, message in self?.helperSetupFinished(ok: ok, message: message) }
        installer.onStep = { [weak self] step in
            guard let self else { return }
            if step != "Done" { self.mirror.toast(step) }
            self.refreshControlUI()
        }
        remote.onDeveloperModeOff = { [weak self] in self?.explainDeveloperMode() }
        remote.onToast = { [weak self] text in self?.mirror.toast(text) }
        remote.onGestureUnavailable = { [weak self] which in self?.gestureUnavailable(which) }
        captureStateChanged(capture.state)
    }

    private func videoSizeChanged(_ size: CGSize) {
        guard let window else { return }
        let rotated = (size.width > size.height) != (mirror.videoSize.width > mirror.videoSize.height)
        let oldLong = max(window.frame.width, window.frame.height - Self.stripHeight)
        // Rotation: freeze a blurred still of the pre-rotation frame, ease the window across to the phone's new shape
        // behind it (iPhone Mirroring's CustomRotationAnimation look — we can't drive the turn, only follow it), then
        // clear the still once the new orientation has settled, so the picture never smears or flashes as it turns.
        if rotated { mirror.freeze(using: source == .wifi ? wireless.snapshot() : capture.snapshot()) }
        mirror.videoSize = size
        if source == .cable, case .live(let name) = capture.state, capture.screenDevice != followed {
            rememberPhone(name: name)   // the picture has come, and tells more about which device it is
            followScreen()
        }
        if rotated, window.isVisible, mirror.isLive {
            animateRotationTurn(keepLongSide: oldLong)
        } else {
            sizeWindow(keepLongSide: oldLong)
        }
        remote.turnsUnnoticed = size.width > size.height || mirror.spec.kind == .pad
        if rotated {
            remote.screenGeometryChanged(landscape: size.width > size.height)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.mirror.unfreeze() }
        }
    }

    /// The phone turned itself (a landscape app, or back): ease the window across to the phone's new shape instead of
    /// snapping. Mirrorcord can't DRIVE the rotation (no orientation channel) — the frames already arrive in the new
    /// orientation from the stream, so this only turns the window to match, the way iPhone Mirroring's
    /// CustomRotationAnimation does. Reuses sizeWindow for the exact target geometry.
    private func animateRotationTurn(keepLongSide: CGFloat) {
        guard let window else { return }
        let before = window.frame
        sizeWindow(keepLongSide: keepLongSide, animate: false)   // computes + applies the new-orientation frame (and corners/aspect)
        let target = window.frame
        guard target != before else { return }
        window.setFrame(before, display: false)                  // back to the old shape, then ease across to the new
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.35
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            window.animator().setFrame(target, display: true)
        }, completionHandler: { [weak self] in
            self?.updateCorners()
            self?.window?.invalidateShadow()
        })
    }

    private func captureStateChanged(_ state: ScreenCapture.State) {
        guard connection != .wifi else {   // the cable's picture is on hold
            if source != .wifi { wifiWaiting() }
            refreshControlUI()
            return
        }
        stopWireless()
        switch state {
        case .askingPermission:
            mirror.isLive = false
            mirror.showEmptyState(symbol: "hand.raised", title: "Allow Camera Access",
                                  detail: "macOS shows a USB iPhone's screen as a camera. Click OK when macOS asks.", busy: true)
        case .permissionDenied:
            mirror.isLive = false
            mirror.showEmptyState(symbol: "video.slash", title: "Camera Access Is Off",
                                  detail: "Turn on Mirrorcord in System Settings > Privacy & Security > Camera, then reopen Mirrorcord.",
                                  button: ("Open Camera Settings", {
                                      NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera")!)
                                  }))
        case .waitingForDevice:
            mirror.isLive = false
            source = .none
            if connection == .cable {
                mirror.showEmptyState(symbol: "cable.connector", title: "Plug In Your iPhone",
                                      detail: "Connect it with a USB cable, unlock it, and tap Trust if it asks.",
                                      button: ("Use Wi-Fi Instead", { [weak self] in self?.use(.wifi) }), busy: true)
            } else {
                mirror.showGlass()   // the choice card is on top
            }
            window?.title = "Mirrorcord"
            liveName = nil
            remote.setEnabled(false, phoneUDID: nil)
            deviceInfo.stop()
            mirror.deviceInfo = nil
        case .waitingForFrames:
            mirror.isLive = false
            mirror.showConnecting(to: modelName)
        case .live(let name):
            mirror.isLive = true
            sizeWindow(keepLongSide: nil)
            source = .cable
            liveName = name
            updateTitle()
            rememberPhone(name: name)
            followScreen()
            window?.makeFirstResponder(mirror)
            noteLiveSession()
            if !capture.hasPicture { mirror.toast("No picture yet. Wake the iPhone or iPad and unlock it.") }
        case .failed(let message):
            mirror.isLive = false
            mirror.showEmptyState(symbol: "iphone.slash", title: "Unable to Connect to iPhone",
                                  detail: message, button: ("Try Again", { [weak self] in self?.capture.reconnect() }))
        }
        refreshControlUI()
    }

    // MARK: Wi-Fi

    /// The clock, the battery and control go to the device that's in the picture.
    private func followScreen() {
        guard let screen = capture.screenDevice else { return }
        followed = screen
        deviceInfo.start(screen: screen)
        remote.setEnabled(controlEnabled, screen: screen)
    }
    private var followed: ScreenDevice?

    /// Remembers the phone on the cable (as usbmuxd spells its UDID): it's the one to look for on Wi-Fi later.
    private func rememberPhone(name: String) {
        guard let screen = capture.screenDevice else { return }
        Task.detached {
            let devices = (try? USBMux.listDevices()) ?? []
            guard let device = screen.find(among: devices) else { return }
            await MainActor.run { [weak self] in self?.knownPhone = (device.udid, name) }
        }
    }

    /// Cable or Wi-Fi: from the card Mirrorcord opens with, the Device menu, or the welcome screen.
    func use(_ choice: Connection) {
        if let window { ConnectionChooser.remove(from: window) }
        guard choice != connection else { return }
        let switching = connection != nil
        connection = choice
        Connection.last = choice
        Log.info("connection: \(choice == .cable ? "cable" : "Wi-Fi")")
        remote.wirelessOnly = choice == .wifi
        if choice == .cable {
            stopCableWatch()
            stopWireless()
            deviceInfo.stop()   // it can be another device that's on the cable
            mirror.deviceInfo = nil
            capture.onHold = false
            startCapture()
        } else {
            capture.onHold = true
        }
        captureStateChanged(capture.state)
        if switching { mirror.toast(choice == .cable ? "Using the cable" : "Using Wi-Fi") }
    }

    @objc func connectWithCable() { use(.cable) }
    @objc func connectOverWiFi() { use(.wifi) }

    /// When Mirrorcord opens, and from the cable button: Cable or Wi-Fi?
    @objc func askHowToConnect() {
        guard let window, window.attachedSheet == nil, !OfferSheet.isShowing(on: window) else { return }
        let current = connection
        ConnectionChooser.show(on: window, suggested: current ?? Connection.last ?? .cable,
                               cancellable: current != nil) { [weak self] choice in
            guard let self else { return }
            if let choice { self.use(choice) }
            self.window?.makeFirstResponder(self.mirror)
        }
    }

    /// Wi-Fi chosen, no Wi-Fi picture yet: look for the phone on Wi-Fi, and watch the cable in case it's needed there
    /// first.
    private func wifiWaiting() {
        mirror.isLive = false
        source = .none
        window?.title = "Mirrorcord"
        liveName = nil
        remote.setEnabled(false, phoneUDID: nil)
        deviceInfo.stop()
        mirror.deviceInfo = nil
        startWireless()
        watchCable()
        showWiFiWaiting()
    }

    /// Wi-Fi is used even with the cable plugged in: the cable may only be charging.
    private func startWireless() {
        guard connection == .wifi, let phone = knownPhone, !wireless.isRunning else { return }
        wireless.start(udid: phone.udid, name: phone.name)
    }

    private func stopWireless() {
        guard wireless.isRunning else { return }
        wireless.stop()
        wifiState = .off
        AirDropRadio.shared.setMirroringOverWiFi(false)
        if source == .wifi { source = .none }
        mirror.usesDirectDisplay = UserDefaults.standard.directDisplay
        remote.wirelessDeviceChanged()
    }

    private func wirelessStateChanged(_ state: WirelessSession.State) {
        guard connection == .wifi else { return }
        wifiState = state
        switch state {
        case .off:
            return
        case .live(let name):
            source = .wifi
            mirror.usesDirectDisplay = true   // the capture preview layer has nothing to show over Wi-Fi
            mirror.isLive = true
            sizeWindow(keepLongSide: nil)
            liveName = name
            cableNews = .nothing   // whatever it needed, it has now: a later drop starts afresh
            restartingPhone = nil
            updateTitle()
            if let window, !ConnectionChooser.isShowing(on: window) { window.makeFirstResponder(mirror) }
            if let phone = knownPhone {
                deviceInfo.start(udid: phone.udid)
                remote.setEnabled(controlEnabled, phoneUDID: phone.udid)
            }
            remote.wirelessDeviceChanged()
            AirDropRadio.shared.setMirroringOverWiFi(true)
            if wifiJustSetUp {
                wifiJustSetUp = false
                mirror.toast("All set. You can unplug the cable now.")
            }
            offerAirDropPauseSoon()
            noteLiveSession()
        case .connecting:
            if source == .wifi {
                mirror.toast("Wi-Fi connection dropped. Reconnecting…")
                leaveWiFiPicture()
            }
            if case .tooOld = cableNews { cableNews = .nothing }   // it was updated: it just passed the version check
            showWiFiWaiting()
        case .searching, .notFound, .needsCable, .failed:
            if source == .wifi { leaveWiFiPicture() }
            showWiFiWaiting()
        }
        refreshControlUI()
    }

    /// The Wi-Fi picture went away (the session keeps looking).
    private func leaveWiFiPicture() {
        source = .none
        mirror.isLive = false
        window?.title = "Mirrorcord"
        AirDropRadio.shared.setMirroringOverWiFi(false)
    }

    /// The message while there's no Wi-Fi picture. What the cable shows comes first (the phone is needed there), then
    /// how the Wi-Fi search is going.
    private func showWiFiWaiting() {
        guard connection == .wifi, source != .wifi else { return }
        let useCable: (String, () -> Void) = ("Use the Cable Instead", { [weak self] in self?.use(.cable) })
        switch cableNews {
        case .untrusted:
            mirror.showEmptyState(symbol: "iphone", title: "Unlock Your iPhone",
                                  detail: "If it asks whether to trust this Mac, tap Trust. Mirrorcord carries on by itself.",
                                  busy: true)
            return
        case .tooOld(let system, let udid):
            let os = system.isPad ? "iPadOS" : "iOS"
            let another = udid == wantedPhone ? "" : "\n\nTo use another iPhone or iPad, plug it in."
            mirror.showEmptyState(symbol: "wifi.exclamationmark", title: "Wi-Fi Needs a Newer \(os)",
                                  detail: "\(system.wifiProblem ?? "")\n\nIf its Settings > General > Software Update offers \(os) 27, update it and plug it in again.\(another)",
                                  button: useCable)
            return
        case .needsDeveloperMode:
            mirror.showEmptyState(symbol: "hammer", title: "Turn On Developer Mode",
                                  detail: "Keep the cable in. On the \(modelName.hasPrefix("iPad") ? "iPad" : "iPhone"), open Settings > Privacy & Security, scroll to the bottom, tap Developer Mode and turn it on.\n\nIt restarts. Then unlock it and tap Turn On. Mirrorcord carries on by itself.",
                                  button: useCable, busy: true)
            return
        case .needsWiFiSwitch(let udid, _):
            mirror.showEmptyState(symbol: "wifi", title: "Turn On Wi-Fi for Your \(modelName)?",
                                  detail: "Mirrorcord turns on \u{201C}Show this iPhone when on Wi-Fi\u{201D} on the iPhone, the same switch as in Finder. Then you can unplug the cable: the iPhone shows up whenever it's on the same Wi-Fi network as this Mac.",
                                  button: ("Turn On Wi-Fi", { [weak self] in self?.enableWiFiOnPhone(udid: udid) }))
            return
        case .nothing, .ready:
            break
        }
        guard knownPhone != nil else {
            mirror.showEmptyState(symbol: "cable.connector", title: "Plug In Your iPhone Once",
                                  detail: "To set up Wi-Fi, connect the iPhone to this Mac with a USB cable, just this once. Unlock it, and tap Trust if it asks.",
                                  button: useCable, busy: true)
            return
        }
        switch wifiState {
        case .off, .searching, .live:
            // Like iPhone Mirroring: "Connecting to" from the start, while it looks.
            mirror.showConnecting(to: modelName)
        case .notFound:
            var localNetwork = ""
            if #available(macOS 15, *) {   // which asks first, and without a yes nothing is ever found
                localNetwork = "\n\nAlso check that Mirrorcord is on in System Settings > Privacy & Security > Local Network."
            }
            mirror.showEmptyState(symbol: "iphone", title: "iPhone Not Found",
                                  detail: "Make sure \u{201C}\(modelName)\u{201D} is near your Mac, powered on, recently unlocked, and on the same Wi-Fi network as this Mac. Still looking…\n\nIf it never shows up, plug it in with the cable once: Mirrorcord checks its Wi-Fi setting.\(localNetwork)",
                                  button: useCable, busy: true)
        case .needsCable:
            mirror.showEmptyState(symbol: "cable.connector", title: "Plug In Your \(modelName) Once",
                                  detail: "To use Wi-Fi, this Mac needs to meet the iPhone over the cable first. Plug it in, unlock it, and tap Trust if it asks.",
                                  button: useCable, busy: true)
        case .connecting:
            mirror.showConnecting(to: modelName)
        case .failed(_, let message):
            mirror.showEmptyState(symbol: "iphone.slash", title: "Unable to Connect to iPhone",
                                  detail: message, button: useCable)
        }
    }

    // MARK: Wi-Fi: the cable, once

    /// Wi-Fi chosen, no Wi-Fi picture: every 1.5 s, see whether the iPhone is on the cable, and if so whether this Mac
    /// knows it and its Wi-Fi switch is on. usbmuxd and lockdown only: no picture, no Camera access.
    private func watchCable() {
        guard cableWatch == nil else { return }
        cableWatch = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.connection == .wifi else { return }
                if self.source != .wifi { await self.checkCable() }
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
        }
    }

    private func stopCableWatch() {
        cableWatch?.cancel()
        cableWatch = nil
        forgetCable()
    }

    /// What was found on the cable no longer counts: look at everything there again.
    private func forgetCable() {
        cableChecked = nil
        cableTooOld = [:]
        cableBystanders = []
        restartingPhone = nil
        cableNews = .nothing
    }

    /// What asking the device on the cable came to.
    private enum CableAnswer {
        case refused   // not trusted yet, or locked
        case silent    // it stopped answering halfway: it's restarting, or the cable came loose
        case looked(name: String, type: String?, missing: Lockdown.MissingForWiFi?, revealed: Bool)
    }

    nonisolated private static func ask(_ device: USBMux.Device, reveal: Bool) -> CableAnswer {
        guard let lockdown = try? Lockdown(device: device) else { return .refused }
        defer { lockdown.close() }
        do {
            let missing = try lockdown.missingForWiFi()
            let name = (try? lockdown.value(key: "DeviceName")) as? String
            let type = (try? lockdown.value(key: "ProductType")) as? String
            let revealed = missing == .developerMode && reveal && (try? lockdown.revealDeveloperModeSwitch()) != nil
            return .looked(name: name ?? "your iPhone", type: type, missing: missing, revealed: revealed)
        } catch {
            return .silent
        }
    }

    /// The known phone, if there is one, as it's compared here.
    private var wantedPhone: String? { knownPhone.map { RemoteControl.normalize($0.udid) } }

    private func checkCable() async {
        let wanted = wantedPhone
        let usb = await Task.detached { ((try? USBMux.listDevices()) ?? []).filter { $0.connectionType == "USB" } }.value
        guard connection == .wifi else { return }
        let plugged = Set(usb.map { RemoteControl.normalize($0.udid) })
        cableTooOld = cableTooOld.filter { plugged.contains($0.key) }   // plugged in again, a device counts again
        cableBystanders.formIntersection(plugged)
        if let phone = restartingPhone {
            if plugged.contains(phone.udid) {
                restartingPhone?.lastSeen = Date()
            } else if phone.lastSeen.timeIntervalSinceNow < -180, !cableBystanders.isEmpty {
                restartingPhone = nil   // that was no restart: the user means one of the others
                cableBystanders = []
            }
        }

        var candidates = usb.filter {
            let id = RemoteControl.normalize($0.udid)
            return cableTooOld[id] == nil && !cableBystanders.contains(id)
        }
        var searchGaveUp = false
        switch wifiState {
        case .notFound, .needsCable, .failed: searchGaveUp = true
        case .off, .searching, .connecting, .live: break
        }
        if let phone = candidates.first(where: { RemoteControl.normalize($0.udid) == wanted }) {
            // Once per plug-in is enough, unless it seemed ready and can't be found.
            let doubtful = searchGaveUp && (cableNews == .ready || cableNews == .nothing)
            guard cableChecked != wanted || (doubtful && cableCheckedAt.timeIntervalSinceNow < -10) else { return }
            candidates = [phone]
        } else if let known = knownPhone, let wanted, !plugged.contains(wanted), !searchGaveUp, WiFiFinder.hasReached(udid: known.udid) {
            candidates = []   // it works over Wi-Fi and gets its chance first: what's plugged in may only be charging
        }
        cableChecked = nil
        guard !candidates.isEmpty else { cableSettled(plugged); return }

        let asked = candidates, revealed = developerModeRevealed
        let (device, answer) = await Task.detached { () -> (USBMux.Device, CableAnswer) in
            var refused: USBMux.Device?
            for device in asked {   // the first that answers, not just the first: another may be locked
                let answer = Self.ask(device, reveal: RemoteControl.normalize(device.udid) != revealed)
                if case .looked = answer { return (device, answer) }
                if case .refused = answer { refused = refused ?? device }
            }
            return refused.map { ($0, .refused) } ?? (asked[0], .silent)
        }.value
        guard connection == .wifi, source != .wifi else { return }
        guard case .looked(let name, let type, let missing, let nowRevealed) = answer else {
            // The known phone being too old matters more than another device being locked.
            if case .refused = answer, wanted.flatMap({ cableTooOld[$0] }) == nil { setCableNews(.untrusted) }
            return
        }
        let id = RemoteControl.normalize(device.udid)
        if case .newerSystem(let system) = missing {
            Log.info("Wi-Fi: the \(system.device) on the cable has \(system.name), too old for mirroring over Wi-Fi")
            cableTooOld[id] = system
            if restartingPhone?.udid == id { restartingPhone = nil }
            if wanted == id { stopWireless() }
            cableSettled(plugged)
            return
        }
        cableChecked = id
        cableCheckedAt = Date()
        if wanted != id {   // a different iPhone: nothing of the last one's stays
            stopWireless()
            deviceInfo.stop()
            mirror.deviceInfo = nil
        }
        knownPhone = (device.udid, name)
        if let type { UserDefaults.standard.set(type, forKey: Self.lastProductTypeKey) }   // so messages name this one
        // What was plugged in before it is only charging. But asked to turn Wi-Fi on for the wrong device, the user pulls
        // that out: then it's the others' turn.
        if missing == nil || (missing == .developerMode && restartingPhone?.udid != id) {
            cableBystanders.formUnion(plugged.subtracting([id]))
        }
        restartingPhone = missing == .developerMode ? (id, Date()) : nil
        switch missing {
        case .developerMode:
            if nowRevealed {
                Log.info("Wi-Fi: Developer Mode is off on the iPhone on the cable; its switch is in Settings now")
                developerModeRevealed = id
            }
            cableChecked = nil   // look again until it's on
            stopWireless()
            setCableNews(.needsDeveloperMode)
        case .wifiSwitch:
            Log.info("Wi-Fi: the iPhone on the cable has Show this iPhone when on Wi-Fi off")
            setCableNews(.needsWiFiSwitch(udid: device.udid, name: name))
        case .newerSystem, nil:
            setCableNews(.ready)
            startWireless()
        }
    }

    /// Nobody on the cable is left to ask: what there is to say, while the search for the known phone goes on.
    private func cableSettled(_ plugged: Set<String>) {
        let wanted = wantedPhone
        let worksOverWiFi = knownPhone.map { WiFiFinder.hasReached(udid: $0.udid) } ?? false
        let old = cableTooOld.filter { !cableBystanders.contains($0.key) }.min { $0.key < $1.key }
        if restartingPhone != nil {
            setCableNews(.needsDeveloperMode)   // the steps stay up until it's back
        } else if let wanted, let system = cableTooOld[wanted] {
            setCableNews(.tooOld(system, udid: wanted))
        } else if !worksOverWiFi, let old {
            setCableNews(.tooOld(old.value, udid: old.key))
        } else if case .tooOld(_, let udid) = cableNews, !plugged.contains(udid), wanted == nil || wanted == udid {
            // Unplugging it doesn't make it any newer.
        } else {
            setCableNews(.nothing)
        }
        if let wanted, !plugged.contains(wanted) { startWireless() }   // unplugged halfway, it may be ready by now
    }

    private func setCableNews(_ news: CableNews) {
        guard news != cableNews else { return }
        cableNews = news
        showWiFiWaiting()
    }

    /// Turns on the phone's "Show this iPhone when on Wi-Fi", over the cable. Only when the user clicks Turn On Wi-Fi.
    private func enableWiFiOnPhone(udid: String) {
        let wanted = RemoteControl.normalize(udid)
        mirror.showEmptyState(symbol: "wifi", title: "Turning On Wi-Fi…", detail: "Keep the cable in for a moment.", busy: true)
        Task.detached { [weak self] in
            var failure: String?
            var others: Set<String> = []
            do {
                let usb = try USBMux.listDevices().filter { $0.connectionType == "USB" }
                others = Set(usb.map { RemoteControl.normalize($0.udid) }).subtracting([wanted])
                guard let device = usb.first(where: { RemoteControl.normalize($0.udid) == wanted }) else {
                    throw NativeError("the iPhone isn't on the cable")
                }
                let lockdown = try Lockdown(device: device)
                defer { lockdown.close() }
                try lockdown.enableWiFiConnections()
                Log.info("Wi-Fi: turned on Show this iPhone when on Wi-Fi (the user clicked Turn On)")
            } catch {
                failure = error.localizedDescription
            }
            let failed = failure, bystanders = others
            await MainActor.run { [weak self] in
                guard let self, self.connection == .wifi else { return }
                if let failed {
                    self.cableChecked = nil   // look again
                    self.cableNews = .nothing
                    self.mirror.toast("Couldn't turn on Wi-Fi: \(failed)")
                    self.showWiFiWaiting()
                } else {
                    self.cableNews = .ready
                    self.cableCheckedAt = Date()
                    self.cableBystanders.formUnion(bystanders)
                    self.wifiJustSetUp = true
                    self.stopWireless()   // start over, so it finds the phone straight away
                    self.startWireless()
                    self.showWiFiWaiting()
                }
            }
        }
    }

    // MARK: Cable / Wi-Fi indicator and the Wi-Fi offers

    /// Once, a few seconds into the first Wi-Fi session: offer to pause the AirDrop radio.
    private func offerAirDropPauseSoon() {
        guard !AirDropRadio.shared.isWanted, !UserDefaults.standard.bool(forKey: AirDropRadio.offerKey) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self, self.source == .wifi, !AirDropRadio.shared.isWanted,
                  !UserDefaults.standard.bool(forKey: AirDropRadio.offerKey) else { return }
            Task.detached {
                guard AirDropRadio.isUp() else { return }
                await MainActor.run { [weak self] in self?.offerAirDropPause() }
            }
        }
    }

    @objc func offerAirDropPause() {
        guard let window, window.attachedSheet == nil, !OfferSheet.isShowing(on: window),
              !ConnectionChooser.isShowing(on: window) else { return }
        let needsPassword = !AirDropRadio.ruleWorks()
        OfferSheet.show(on: window, symbol: "wifi", tint: .systemTeal, title: "Make Wi-Fi mirroring smooth?",
                        message: "Your Mac's AirDrop radio briefly borrows the Wi-Fi about twice a second, which makes the picture stutter. Mirrorcord can pause it while you mirror over Wi-Fi.",
                        points: [
                            .init(symbol: "sparkles", text: "A smooth picture, without the hiccups"),
                            .init(symbol: "arrow.uturn.backward.circle", text: "Stays off while Mirrorcord is open, and comes back on when you quit. AirDrop and Handoff pause until then."),
                            .init(symbol: needsPassword ? "lock" : "checkmark.circle",
                                  text: needsPassword ? "macOS asks for your password once" : "Already allowed on this Mac: no password needed"),
                        ],
                        primary: "Make It Smooth") { [weak self] yes in
            UserDefaults.standard.set(true, forKey: AirDropRadio.offerKey)
            guard yes else {
                Log.info("AirDrop radio: offer declined")
                self?.mirror.toast("OK. You can change this any time in the Device menu.")
                return
            }
            // After the sheet has gone, so macOS's password box isn't stacked on it.
            DispatchQueue.main.async { self?.enableAirDropPause() }
        }
    }

    private func enableAirDropPause() {
        if !AirDropRadio.ruleWorks() {
            if case .failure(let error) = AirDropRadio.installRule() {
                if error.localizedDescription != "CANCELLED" {
                    Log.error("AirDrop radio: setup failed: \(error.localizedDescription)")
                    mirror.toast("Couldn't set that up: \(error.localizedDescription)")
                } else {
                    mirror.toast("Nothing changed. The AirDrop radio stays on.")
                }
                return
            }
        }
        AirDropRadio.shared.isWanted = true
        mirror.toast(source == .wifi ? "AirDrop radio paused while mirroring over Wi-Fi" : "The AirDrop radio will pause while mirroring over Wi-Fi")
        refreshControlUI()
    }

    @objc func toggleAirDropPause() {
        if AirDropRadio.shared.isWanted {
            AirDropRadio.shared.isWanted = false
            mirror.toast("AirDrop radio stays on. The Wi-Fi picture may stutter a little.")
            refreshControlUI()
        } else {
            offerAirDropPause()
        }
    }

    /// Before the app quits: the phone stops sharing its screen, and the AirDrop radio is back on.
    func prepareToQuit() {
        wireless.stopNow()
        AirDropRadio.shared.resumeBeforeQuit()
    }

    /// An iPad's status bar is so thin that all of it lies under the window's title bar, so a pull from the top moved the
    /// window. An iPhone's reaches further down, and there the top of the window stays a place to drag it by.
    private func updateTopTouches() {
        topTouches.isHidden = !(mirror.isLive && mirror.spec.kind == .pad)
    }

    private func refreshControlUI() {
        guard controlButton != nil else { return }
        let state = remote.state
        var (color, tip): (NSColor, String)
        switch state {
        case .off: (color, tip) = (.secondaryLabelColor, "Control is off. Click to control the iPhone (⌘K).")
        case .noPhone: (color, tip) = (.systemOrange, "Control: waiting for the iPhone.")
        case .helperNotRunning(let why): (color, tip) = (.systemOrange, "Control isn't running: \(why). Retrying…")
        case .connecting: (color, tip) = (.systemYellow, "Control: connecting…")
        case .ready(let ios):
            let engine = RemoteControl.Engine.current.title
            (color, tip) = (.systemGreen, "Control is on (\(engine) engine\(ios.map { ", iOS \($0)" } ?? "")). Click to turn off (⌘K).")
        case .failed(let m): (color, tip) = (.systemRed, "Control problem: \(m)")
        }
        if installer.isRunning { (color, tip) = (.systemYellow, "Setting up the Python engine: \(installer.currentStep ?? "starting…")") }
        else if remote.helperMissing { tip = "The Python engine isn't set up yet. Click to set it up." }
        tip = tip.forDevice
        sizeButton.toolTip = "iPhone Size (⌘9)".forDevice
        updateTopTouches()
        controlButton.tint = color
        controlButton.image = NSImage(systemSymbolName: state == .off ? "hand.tap" : "hand.tap.fill", accessibilityDescription: tip)
        controlButton.toolTip = tip
        // Like Apple's: nothing to see while control just works. The hand shows when control needs a look, and
        // never before there's a picture.
        controlButton.isHidden = !mirror.isLive || (state.isReady && !installer.isRunning)
        for b in phoneButtons { b.looksEnabled = state.isReady }
    }

    private func applyKeepOnTop() {
        window?.level = keepOnTop ? .floating : .normal
        if controlButton != nil { refreshControlUI() }
    }

    /// The device's model, and today's date on the phone: an iPhone's status bar has no room for it.
    private func updateTitle() {
        guard liveName != nil else { return }
        var title = modelName + (source == .wifi ? "  ·  Wi-Fi" : source == .cable ? "  ·  Cable" : "")
        if let info = mirror.deviceInfo, mirror.showsRealStatusBar, mirror.spec.kind == .phone {
            let f = DateFormatter()
            f.timeZone = info.timeZone
            f.locale = info.locale
            f.setLocalizedDateFormatFromTemplate("EEEdMMM")
            title += "  ·  " + f.string(from: Date().addingTimeInterval(info.clockOffset))
        }
        if window?.title != title { window?.title = title }
        if dateTimer == nil {
            dateTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
                DispatchQueue.main.async { self?.updateTitle() }
            }
        }
    }

    @objc func toggleRealStatusBar() {
        mirror.showsRealStatusBar.toggle()
        updateTitle()
        mirror.toast(mirror.showsRealStatusBar ? "Showing the iPhone's real time and battery"
                                               : "Showing iOS's own 9:41 status bar")
    }

    /// Window > iPad Status Bar: how the iPad's clock is written.
    @objc func choosePadClock(_ sender: NSMenuItem) {
        guard let choice = (sender.representedObject as? String).flatMap(PadClock.init) else { return }
        UserDefaults.standard.set(choice.rawValue, forKey: PadClock.key)
    }

    @objc func choosePhoneClock(_ sender: NSMenuItem) {
        guard let choice = (sender.representedObject as? String).flatMap(PadClock.init) else { return }
        UserDefaults.standard.set(choice.rawValue, forKey: PhoneClock.clockKey)
    }

    @objc func togglePhonePercentage() {
        UserDefaults.standard.set(PhoneClock.showsPercentage, forKey: PhoneClock.hidesPercentageKey)
    }

    @objc func togglePadDate() {
        UserDefaults.standard.set(!UserDefaults.standard.bool(forKey: PadClock.hidesDateKey), forKey: PadClock.hidesDateKey)
    }

    // MARK: Actions (also reached from the menu bar)

    @objc func pressHome() { mirror.finishAccent(); remote.press(.home) }
    @objc func openAppSwitcher() { mirror.finishAccent(); remote.openAppSwitcher(hasHomeButton: mirror.spec.hasHomeButton) }
    @objc func openSpotlight() { mirror.finishAccent(); remote.openSpotlight() }
    @objc func openControlCenter() { mirror.finishAccent(); remote.openControlCenter(hasHomeButton: mirror.spec.hasHomeButton) }
    @objc func volumeUp() { remote.press(.volumeUp) }
    @objc func volumeDown() { remote.press(.volumeDown) }
    @objc func lockPhone() { mirror.finishAccent(); remote.lockPhone() }
    @objc func reconnect() {
        if connection == .wifi {
            stopWireless()
            forgetCable()
            wifiWaiting()
        } else if connection == .cable {
            capture.reconnect()
        }
    }

    @objc func toggleKeepOnTop() {
        keepOnTop.toggle()
        mirror.toast(keepOnTop ? "Mirrorcord stays on top of other windows" : "Mirrorcord no longer stays on top")
    }

    @objc func toggleControl() {
        if controlEnabled, remote.helperMissing { offerHelperSetup(); return }
        controlEnabled.toggle()
        if case .live = capture.state {
            remote.setEnabled(controlEnabled, screen: capture.screenDevice)
        } else if source == .wifi {
            remote.setEnabled(controlEnabled, phoneUDID: knownPhone?.udid)
        }
        if !controlEnabled { mirror.toast("Control off: view only") }
        refreshControlUI()
    }

    // MARK: Control engine

    /// Switches between the built-in engine and the Python one, and reconnects right away.
    func setEngine(_ engine: RemoteControl.Engine) {
        guard engine != RemoteControl.Engine.current else { return }
        remote.use(engine)
        mirror.toast(engine == .native ? "Control engine: Native (built in)" : "Control engine: Python (pymobiledevice3)")
        refreshControlUI()
    }

    @objc func useNativeEngine() { setEngine(.native) }
    @objc func usePythonEngine() { setEngine(.python) }

    // MARK: One-time request for a GitHub star

    static let repoPage = URL(string: "https://github.com/az-13/mirrorcord")!
    private static let liveSessionsKey = "liveSessions"
    private static let starAskedKey = "starPromptShown"
    private var countedThisLaunch = false
    private var starAskPending = false

    /// Counts launches where the picture worked. From the third one, after a couple of minutes of use, Mirrorcord
    /// asks once whether the user would star the project. It never asks again, whatever the answer.
    private func noteLiveSession() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: Self.starAskedKey) else { return }
        if !countedThisLaunch {
            countedThisLaunch = true
            defaults.set(defaults.integer(forKey: Self.liveSessionsKey) + 1, forKey: Self.liveSessionsKey)
        }
        guard defaults.integer(forKey: Self.liveSessionsKey) >= 3 else { return }
        let testDelay = defaults.double(forKey: "starPromptDelay")   // for testing: -starPromptDelay 5
        scheduleStarAsk(after: testDelay > 0 ? testDelay : 120)
    }

    private func scheduleStarAsk(after delay: Double) {
        guard !starAskPending else { return }
        starAskPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.starAskPending = false
            self.askForStar()
        }
    }

    private func askForStar() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: Self.starAskedKey), mirror.isLive else { return }
        // Wait until the user is looking at the window and nothing else is on it.
        guard NSApp.isActive, let window, window.isVisible, window.attachedSheet == nil, !installer.isRunning else {
            scheduleStarAsk(after: 30); return
        }
        defaults.set(true, forKey: Self.starAskedKey)
        Log.info("asking once for a GitHub star")
        let alert = NSAlert()
        alert.messageText = "Is Mirrorcord useful to you?"
        alert.informativeText = """
        Mirrorcord is free and open source. A star on GitHub helps other people find it.

        Mirrorcord won't ask again. You can always find this in Help > Star Mirrorcord on GitHub.
        """
        alert.addButton(withTitle: "Star on GitHub")
        alert.addButton(withTitle: "No Thanks").keyEquivalent = "\u{1b}"
        alert.beginSheetModal(for: window) { response in
            Log.info("star request: \(response == .alertFirstButtonReturn ? "opened GitHub" : "no thanks")")
            if response == .alertFirstButtonReturn { NSWorkspace.shared.open(Self.repoPage) }
        }
    }

    // MARK: One-time setup of the Python engine

    private func offerHelperSetup() {
        guard !installer.isRunning, let window, window.isVisible, window.attachedSheet == nil,
              let script = TouchHelper.installerScript else { return }
        let alert = NSAlert()
        alert.messageText = "Set up the Python engine?"
        alert.informativeText = """
        The Python engine uses pymobiledevice3, a free, open-source tool. One click sets it up: it downloads about \
        200 MB, plus Python if your Mac doesn't have it, and takes a few minutes. Everything stays in Mirrorcord's \
        own folder.

        You don't need this for the Native engine, which is built in and faster.
        """
        alert.addButton(withTitle: "Set Up")
        alert.addButton(withTitle: "Use Native Instead")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            if response == .alertFirstButtonReturn {
                self.runHelperSetup(script: script)
            } else {
                self.setEngine(.native)
            }
        }
    }

    private func runHelperSetup(script: URL) {
        do {
            try installer.start(script: script)
            remote.setupRunning = true
            mirror.toast("Setting up the Python engine… this takes a few minutes.")
        } catch {
            mirror.toast("Couldn't start the setup: \(error.localizedDescription)")
        }
        refreshControlUI()
    }

    private func helperSetupFinished(ok: Bool, message: String) {
        remote.setupRunning = false
        refreshControlUI()
        if ok {
            mirror.toast("The Python engine is set up. Connecting…")
            remote.retryNow()
            return
        }
        guard let window, let script = TouchHelper.installerScript else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "The Python engine's setup didn't finish"
        alert.informativeText = message
        alert.addButton(withTitle: "Try Again")
        alert.addButton(withTitle: "Use Native Instead")
        alert.addButton(withTitle: "Show Log File")
        alert.beginSheetModal(for: window) { [weak self] response in
            switch response {
            case .alertFirstButtonReturn:
                self?.runHelperSetup(script: script)
            case .alertSecondButtonReturn:
                self?.setEngine(.native)
            case .alertThirdButtonReturn:
                let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Mirrorcord.log")
                NSWorkspace.shared.activateFileViewerSelecting([url])
            default:
                break
            }
        }
    }

    /// Developer Mode is off: the helper has already unhidden its switch, so walk the user through turning it on.
    private func explainDeveloperMode() {
        guard let window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "Turn on Developer Mode on your iPhone".forDevice
        alert.informativeText = """
        Touch control uses the iPhone's developer features, which are off until you switch them on:

        1. On the iPhone, open Settings > Privacy & Security.
        2. Scroll to the bottom, tap Developer Mode and turn it on.
        3. Tap Restart. After the restart, unlock the iPhone and tap Turn On.

        Mirrorcord connects by itself once that's done. The picture keeps working in the meantime.
        """.forDevice
        alert.addButton(withTitle: "OK")
        alert.beginSheetModal(for: window)
    }

    /// A touch gesture the active control engine genuinely can't perform (unlike a transient not-ready state): a
    /// first-class alert, the way iPhone Mirroring surfaces its "Touch Gestures Unavailable" alert, instead of a
    /// passing toast. Reached from `remote.onGestureUnavailable`.
    private func gestureUnavailable(_ which: RemoteControl.GestureUnavailable) {
        guard let window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        switch which {
        case .pinchNeedsNativeEngine:
            alert.messageText = "Pinch to Zoom Needs the Native Engine"
            alert.informativeText = """
            Pinching and zooming send two fingers to the iPhone at once, which only the Native control engine can \
            do. The Python engine is on right now.

            Switch to the Native engine to pinch and zoom with the trackpad.
            """.forDevice
            alert.addButton(withTitle: "Use Native Engine")
            alert.addButton(withTitle: "Not Now").keyEquivalent = "\u{1b}"
            alert.beginSheetModal(for: window) { [weak self] response in
                if response == .alertFirstButtonReturn { self?.setEngine(.native) }
            }
        case .pinchUnsupportedByWDA:
            alert.messageText = "Pinch to Zoom Isn't Available"
            alert.informativeText = """
            Pinching and zooming send two fingers to the iPhone at once. The WebDriverAgent control path can't send \
            them.

            Mirrorcord's built-in Native engine can: turn off the wdaURL setting to use it.
            """.forDevice
            alert.addButton(withTitle: "OK")
            alert.beginSheetModal(for: window)
        }
    }

    @objc func toggleShowClicks() {
        mirror.showsClicks.toggle()
        mirror.toast(mirror.showsClicks ? "Showing a circle where you click" : "Clicks are no longer shown")
    }

    @objc func toggleSound() {
        soundMuted.toggle()
        mirror.toast(soundMuted ? "iPhone sound muted on the Mac" : "Playing iPhone sound on the Mac")
    }

    @objc func saveScreenshot() {
        guard let image = source == .wifi ? wireless.snapshot() : capture.snapshot() else { mirror.toast("No iPhone picture yet."); return }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first!
        let url = desktop.appendingPathComponent("iPhone Screenshot \(formatter.string(from: Date())).png".forDevice)
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, image, nil)
        if CGImageDestinationFinalize(dest) {
            mirror.flash()
            mirror.toast("Saved \"\(url.lastPathComponent)\" to your Desktop")
            Log.info("screenshot saved \(url.path)")
        } else {
            mirror.toast("Couldn't save the screenshot.")
        }
    }

    @objc func showLatency() {
        let alert = NSAlert()
        alert.messageText = "How fast is control?"
        alert.informativeText = (remote.stats.report()
            + "\n\nTimes are measured on this Mac. \"Tap -> screen changes\" is the full trip: your click goes to the iPhone, "
            + "the iPhone redraws, and the new picture arrives here.").forDevice
        alert.addButton(withTitle: "OK")
        if let window { alert.beginSheetModal(for: window) } else { alert.runModal() }
    }

    /// 1 Mac point = 1 iPhone point.
    @objc func actualSize() {
        let points = mirror.spec.screenPoints
        let video = mirror.videoSize
        sizeWindow(keepLongSide: points.height > 0 ? max(points.width, points.height) : max(video.width, video.height) / 2)
    }

    /// The phone's present long side on the Mac, in points.
    private var phoneLongSide: CGFloat { max(mirror.bounds.width, mirror.bounds.height) }

    @objc func zoomIn() { sizeWindow(keepLongSide: phoneLongSide * 1.2) }
    @objc func zoomOut() { sizeWindow(keepLongSide: max(phoneLongSide / 1.2, 280)) }

    /// The phone as big on this Mac's screen as it is in your hand.
    @objc func iPhoneSize() {
        guard let screen = window?.screen ?? NSScreen.main,
              let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return }
        let millimetres = CGDisplayScreenSize(CGDirectDisplayID(number.uint32Value))
        guard millimetres.width > 10 else { actualSize(); return }
        let pointsPerInch = screen.frame.width / (millimetres.width / 25.4)
        let type = mirror.deviceInfo?.productType ?? UserDefaults.standard.string(forKey: Self.lastProductTypeKey)
        let inches = mirror.spec.screenHeightInches(productType: type)
        Log.info(String(format: "iPhone Size: %.2f in tall, %.0f points per inch here", inches, pointsPerInch))
        sizeWindow(keepLongSide: inches * pointsPerInch)
    }

    @objc func toggleAlwaysShowToolbar() {
        alwaysShowToolbar.toggle()
        pointer(inside: pointerInside)
    }

    func validate(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(toggleKeepOnTop): item.state = keepOnTop ? .on : .off
        case #selector(toggleControl): item.title = "Control iPhone".forDevice; item.state = controlEnabled ? .on : .off
        case #selector(toggleSound): item.title = "Mute iPhone Sound on Mac".forDevice; item.state = soundMuted ? .on : .off
        case #selector(toggleShowClicks): item.state = mirror.showsClicks ? .on : .off
        case #selector(toggleRealStatusBar): item.state = mirror.showsRealStatusBar ? .on : .off
        // Only an iPad on the cable has its bar painted this way.
        case #selector(choosePadClock(_:)):
            item.state = item.representedObject as? String == PadClock.chosen.rawValue ? .on : .off
            return source == .cable && mirror.showsRealStatusBar && mirror.spec.kind == .pad
        case #selector(togglePadDate):
            item.state = UserDefaults.standard.bool(forKey: PadClock.hidesDateKey) ? .off : .on
            return source == .cable && mirror.showsRealStatusBar && mirror.spec.kind == .pad
        case #selector(choosePhoneClock(_:)):
            item.state = item.representedObject as? String == PhoneClock.clock.rawValue ? .on : .off
            return source == .cable && mirror.showsRealStatusBar && mirror.spec.kind == .phone
        case #selector(togglePhonePercentage):
            item.state = PhoneClock.showsPercentage ? .on : .off
            return source == .cable && mirror.showsRealStatusBar && mirror.spec.kind == .phone
        case #selector(useNativeEngine): item.state = RemoteControl.Engine.current == .native ? .on : .off
        case #selector(usePythonEngine): item.state = RemoteControl.Engine.current == .python ? .on : .off
        case #selector(pressHome), #selector(openAppSwitcher), #selector(volumeUp), #selector(volumeDown), #selector(lockPhone),
             #selector(openSpotlight), #selector(openControlCenter):
            return remote.state.isReady
        case #selector(toggleAlwaysShowToolbar): item.state = alwaysShowToolbar ? .on : .off
        case #selector(saveScreenshot), #selector(actualSize), #selector(zoomIn), #selector(zoomOut), #selector(iPhoneSize):
            if source == .wifi { return true }
            if case .live = capture.state { return true }
            return false
        case #selector(connectWithCable): item.state = connection == .cable ? .on : .off
        case #selector(connectOverWiFi): item.state = connection == .wifi ? .on : .off
        case #selector(toggleAirDropPause): item.state = AirDropRadio.shared.isWanted ? .on : .off
        default: break
        }
        return true
    }
}
