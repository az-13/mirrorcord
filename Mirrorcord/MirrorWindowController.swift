import AppKit
import AVFoundation
import UniformTypeIdentifiers

/// The one window: live iPhone screen on top, a slim strip of iPhone buttons underneath.
@MainActor
final class MirrorWindowController: NSWindowController, NSWindowDelegate {
    static let stripHeight: CGFloat = 40

    let capture = ScreenCapture()
    let remote = RemoteControl()
    /// The picture over Wi-Fi, while the cable is out.
    let wireless = WirelessSession()
    private let mirror = MirrorView()
    private let strip = NSStackView()
    private var controlButton: NSButton!
    private var pinButton: NSButton!
    /// Cable or Wi-Fi, at a glance (and the way to the Wi-Fi offers).
    private var linkButton: NSButton!
    private var phoneButtons: [NSButton] = []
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
    /// With Wi-Fi chosen, what the cable shows: the iPhone is needed there once, to meet this Mac and to have its
    /// Wi-Fi switch turned on.
    private enum CableNews: Equatable { case nothing, untrusted, needsWiFiSwitch(udid: String, name: String), ready }
    private var cableNews = CableNews.nothing
    private var cableWatch: Task<Void, Never>?
    /// The phone on the cable that has been looked at (normalized UDID): once per plug-in.
    private var cableChecked: String?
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
    var soundMuted = UserDefaults.standard.bool(forKey: "soundMuted") {
        didSet { UserDefaults.standard.set(soundMuted, forKey: "soundMuted"); capture.soundVolume = soundMuted ? 0 : 1 }
    }

    private var captureStarted = false

    /// Nothing connects until `use(_:)`: the choice of cable or Wi-Fi comes first.
    init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 640 + Self.stripHeight),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "Mirrorcord"
        window.titlebarAppearsTransparent = true
        window.backgroundColor = NSColor(calibratedWhite: 0.09, alpha: 1)
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 240, height: 240)
        window.collectionBehavior = [.fullScreenAuxiliary]
        super.init(window: window)
        window.delegate = self
        buildContent()
        sizeWindow(keepLongSide: nil)
        window.center()
        window.setFrameAutosaveName("MirrorcordMain")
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
            if source == .wifi, let liveName { return ("\(liveName) is connected over Wi-Fi", .systemGreen) }
            switch cableNews {
            case .untrusted: return ("Unlock your iPhone and tap Trust if it asks", .systemYellow)
            case .needsWiFiSwitch(_, let name): return ("Found \(name). You'll turn on its Wi-Fi in a moment", .systemGreen)
            case .nothing, .ready: break
            }
            guard let phone = knownPhone else { return ("Waiting for your iPhone on the cable…", .systemOrange) }
            switch wifiState {
            case .notFound: return ("Can't find \(phone.name) on Wi-Fi yet. Still looking…", .systemOrange)
            case .needsCable: return ("Plug \(phone.name) in with the cable once", .systemOrange)
            case .failed(_, let message): return (message, .systemRed)
            case .connecting: return ("Connecting to \(phone.name) over Wi-Fi…", .systemYellow)
            default: return ("Looking for \(phone.name) on Wi-Fi…", .systemYellow)
            }
        }
        guard captureStarted else { return ("Getting ready…", .systemYellow) }
        switch capture.state {
        case .askingPermission: return ("Click OK when macOS asks for Camera and Microphone access", .systemYellow)
        case .permissionDenied: return ("Camera access is off: turn it on in System Settings > Privacy & Security > Camera", .systemRed)
        case .waitingForDevice: return ("Waiting for your iPhone…", .systemOrange)
        case .waitingForFrames(let name): return ("Connecting to \(name)…", .systemYellow)
        case .live(let name): return ("\(name) is connected", .systemGreen)
        case .failed(let message): return ("Couldn't show the iPhone: \(message)", .systemRed)
        }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    // MARK: Layout

    private func buildContent() {
        guard let content = window?.contentView else { return }
        mirror.translatesAutoresizingMaskIntoConstraints = false
        mirror.remote = remote
        mirror.previewLayer.session = capture.session
        content.addSubview(mirror)

        func button(_ symbol: String, _ tip: String, _ action: Selector) -> NSButton {
            let b = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: tip)!, target: self, action: action)
            b.isBordered = false
            b.toolTip = tip
            b.contentTintColor = NSColor(calibratedWhite: 0.85, alpha: 1)
            b.symbolConfiguration = .init(pointSize: 15, weight: .regular)
            b.setButtonType(.momentaryChange)
            b.widthAnchor.constraint(equalToConstant: 28).isActive = true
            return b
        }
        let home = button("house", "Home (⇧⌘H)", #selector(pressHome))
        let switcher = button("square.stack", "App Switcher (⌃⇧⌘H)", #selector(openAppSwitcher))
        let volDown = button("speaker.wave.1", "Volume Down (⌘↓)", #selector(volumeDown))
        let volUp = button("speaker.wave.3", "Volume Up (⌘↑)", #selector(volumeUp))
        let lock = button("lock", "Lock iPhone (⌘L)", #selector(lockPhone))
        phoneButtons = [home, switcher, volDown, volUp, lock]
        let shot = button("camera", "Save Screenshot to Desktop (⌘S)", #selector(saveScreenshot))
        linkButton = button("cable.connector", "", #selector(linkButtonClicked))
        linkButton.isHidden = true
        pinButton = button("pin", "Keep on Top (⌥⌘T)", #selector(toggleKeepOnTop))
        controlButton = button("hand.tap", "Control iPhone (⌘K)", #selector(toggleControl))
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        for v in phoneButtons + [spacer, linkButton!, shot, pinButton!, controlButton!] as [NSView] { strip.addArrangedSubview(v) }
        strip.orientation = .horizontal
        strip.spacing = 6
        strip.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
        strip.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(strip)

        NSLayoutConstraint.activate([
            mirror.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            mirror.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            mirror.topAnchor.constraint(equalTo: content.topAnchor),
            mirror.bottomAnchor.constraint(equalTo: strip.topAnchor),
            strip.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            strip.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            strip.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            strip.heightAnchor.constraint(equalToConstant: Self.stripHeight),
        ])
        refreshControlUI()
    }

    /// Resizes the window so the iPhone image fills it exactly. When the phone rotates, the long side is kept.
    private func sizeWindow(keepLongSide: CGFloat?) {
        let video = mirror.videoSize
        guard let window, video.width > 0, video.height > 0 else { return }
        let screen = (window.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let maxW = screen.width - 40, maxH = screen.height - 40 - Self.stripHeight - 28
        let portrait = video.height >= video.width
        var long = keepLongSide ?? min(portrait ? screen.height * 0.72 : screen.width * 0.6, 760)
        var w: CGFloat, h: CGFloat
        if portrait { h = long; w = long * video.width / video.height } else { w = long; h = long * video.height / video.width }
        if w > maxW { let k = maxW / w; w *= k; h *= k }
        if h > maxH { let k = maxH / h; w *= k; h *= k }
        long = max(w, h)
        let content = NSSize(width: w.rounded(), height: (h + Self.stripHeight).rounded())
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: content))
        let old = window.frame
        frame.origin = NSPoint(x: old.midX - frame.width / 2, y: old.maxY - frame.height)   // keep top edge in place
        frame.origin.x = min(max(frame.origin.x, screen.minX), screen.maxX - frame.width)
        frame.origin.y = min(max(frame.origin.y, screen.minY), screen.maxY - frame.height)
        window.setFrame(frame, display: true, animate: window.isVisible)
    }

    // MARK: Drawing only what can be seen

    func windowDidChangeOcclusionState(_ notification: Notification) { updateDrawing() }
    func windowDidBecomeKey(_ notification: Notification) { updateDrawing() }
    func windowDidResignKey(_ notification: Notification) { updateDrawing() }

    /// Hidden, minimized or covered: draw nothing. Visible behind another app: draw at most 30 fps.
    private func updateDrawing() {
        guard let window else { return }
        mirror.direct.setWindow(visible: window.occlusionState.contains(.visible), focused: window.isKeyWindow)
    }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        let video = mirror.videoSize
        guard video.width > 0 else { return frameSize }
        var content = sender.contentRect(forFrameRect: NSRect(origin: .zero, size: frameSize)).size
        content.height = (content.width * video.height / video.width + Self.stripHeight).rounded()
        return sender.frameRect(forContentRect: NSRect(origin: .zero, size: content)).size
    }

    // MARK: Wiring

    private func wire() {
        capture.soundVolume = soundMuted ? 0 : 1
        capture.onStateChange = { [weak self] state in self?.captureStateChanged(state) }
        capture.onVideoSizeChange = { [weak self] size in self?.videoSizeChanged(size) }
        deviceInfo.onUpdate = { [weak self] info in
            self?.mirror.deviceInfo = info
            self?.updateTitle()
            self?.refreshLinkButton()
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
        wireless.onSampleBuffer = { sampleBuffer in direct.enqueue(sampleBuffer) }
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
        captureStateChanged(capture.state)
    }

    private func videoSizeChanged(_ size: CGSize) {
        guard let window else { return }
        let rotated = (size.width > size.height) != (mirror.videoSize.width > mirror.videoSize.height)
        let oldContent = window.contentRect(forFrameRect: window.frame).size
        let oldLong = max(oldContent.width, oldContent.height - Self.stripHeight)
        mirror.videoSize = size
        sizeWindow(keepLongSide: oldLong)
        if rotated { remote.screenGeometryChanged() }
    }

    private func captureStateChanged(_ state: ScreenCapture.State) {
        guard connection != .wifi else {   // the cable's picture is on hold
            if source != .wifi { wifiWaiting() }
            refreshControlUI()
            refreshLinkButton()
            return
        }
        stopWireless()
        switch state {
        case .askingPermission:
            mirror.isLive = false
            mirror.showEmptyState(symbol: "hand.raised", title: "Allow Camera access",
                                  detail: "macOS shows a USB iPhone's screen as a camera. Click OK when macOS asks.", busy: true)
        case .permissionDenied:
            mirror.isLive = false
            mirror.showEmptyState(symbol: "video.slash", title: "Camera access is off",
                                  detail: "Turn on Mirrorcord in System Settings > Privacy & Security > Camera, then reopen Mirrorcord.",
                                  button: ("Open Camera Settings", {
                                      NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera")!)
                                  }))
        case .waitingForDevice:
            mirror.isLive = false
            source = .none
            if connection == .cable {
                mirror.showEmptyState(symbol: "cable.connector", title: "Plug in your iPhone",
                                      detail: "Connect it with a USB cable, unlock it, and tap Trust if it asks.",
                                      button: ("Use Wi-Fi Instead", { [weak self] in self?.use(.wifi) }), busy: true)
            } else {
                mirror.showEmptyState(symbol: "iphone", title: "", detail: "")   // the choice card is on top
            }
            window?.title = "Mirrorcord"
            liveName = nil
            remote.setEnabled(false, phoneUDID: nil)
            deviceInfo.stop()
            mirror.deviceInfo = nil
        case .waitingForFrames(let name):
            mirror.isLive = false
            mirror.showEmptyState(symbol: "iphone", title: "Connecting to \(name)…",
                                  detail: "Getting the picture. The first time can take about 10 seconds. Keep the iPhone unlocked.",
                                  busy: true)
        case .live(let name):
            mirror.isLive = true
            source = .cable
            liveName = name
            updateTitle()
            rememberPhone(name: name)
            if let udid = capture.deviceUniqueID { deviceInfo.start(udid: udid) }
            window?.makeFirstResponder(mirror)
            remote.setEnabled(controlEnabled, phoneUDID: capture.deviceUniqueID)
            noteLiveSession()
        case .failed(let message):
            mirror.isLive = false
            mirror.showEmptyState(symbol: "exclamationmark.triangle", title: "Couldn't show the iPhone",
                                  detail: message, button: ("Try Again", { [weak self] in self?.capture.reconnect() }))
        }
        refreshControlUI()
        refreshLinkButton()
    }

    // MARK: Wi-Fi

    /// Remembers the phone on the cable (as usbmuxd spells its UDID): it's the one to look for on Wi-Fi later.
    private func rememberPhone(name: String) {
        guard let unique = capture.deviceUniqueID else { return }
        let wanted = RemoteControl.normalize(unique)
        Task.detached {
            let devices = (try? USBMux.listDevices()) ?? []
            guard let device = devices.first(where: { RemoteControl.normalize($0.udid) == wanted }) else { return }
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
            liveName = name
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
            showWiFiWaiting()
        case .searching, .notFound, .needsCable, .failed:
            if source == .wifi { leaveWiFiPicture() }
            showWiFiWaiting()
        }
        refreshControlUI()
        refreshLinkButton()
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
            mirror.showEmptyState(symbol: "iphone", title: "Unlock your iPhone",
                                  detail: "If it asks whether to trust this Mac, tap Trust. Mirrorcord carries on by itself.",
                                  busy: true)
            return
        case .needsWiFiSwitch(let udid, let name):
            mirror.showEmptyState(symbol: "wifi", title: "Turn on Wi-Fi for \(name)?",
                                  detail: "Mirrorcord turns on \u{201C}Show this iPhone when on Wi-Fi\u{201D} on the iPhone, the same switch as in Finder. Then you can unplug the cable: the iPhone shows up whenever it's on the same Wi-Fi network as this Mac.",
                                  button: ("Turn On Wi-Fi", { [weak self] in self?.enableWiFiOnPhone(udid: udid) }))
            return
        case .nothing, .ready:
            break
        }
        guard let phone = knownPhone else {
            mirror.showEmptyState(symbol: "cable.connector", title: "Plug in your iPhone once",
                                  detail: "To set up Wi-Fi, connect the iPhone to this Mac with a USB cable, just this once. Unlock it, and tap Trust if it asks.",
                                  button: useCable, busy: true)
            return
        }
        switch wifiState {
        case .off, .searching, .live:
            mirror.showEmptyState(symbol: "wifi", title: "Looking for \(phone.name) on Wi-Fi…",
                                  detail: "Keep it unlocked, on the same Wi-Fi network as this Mac.", busy: true)
        case .notFound(let name):
            mirror.showEmptyState(symbol: "wifi.exclamationmark", title: "Can't find \(name) on Wi-Fi",
                                  detail: "Make sure it's unlocked and on the same Wi-Fi network as this Mac. Still looking…\n\nIf it never shows up, plug it in with the cable once: Mirrorcord checks its Wi-Fi setting.",
                                  button: useCable, busy: true)
        case .needsCable(let name):
            mirror.showEmptyState(symbol: "cable.connector", title: "Plug in \(name) once",
                                  detail: "To use Wi-Fi, this Mac needs to meet the iPhone over the cable first. Plug it in, unlock it, and tap Trust if it asks.",
                                  button: useCable, busy: true)
        case .connecting(let name):
            mirror.showEmptyState(symbol: "wifi", title: "Connecting to \(name) over Wi-Fi…",
                                  detail: "Getting the picture. Keep the iPhone unlocked.", busy: true)
        case .failed(let name, let message):
            mirror.showEmptyState(symbol: "exclamationmark.triangle", title: "Can't show \(name) over Wi-Fi",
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
        cableChecked = nil
        cableNews = .nothing
    }

    private func checkCable() async {
        let wanted = knownPhone.map { RemoteControl.normalize($0.udid) }
        let found = await Task.detached { () -> USBMux.Device? in
            let usb = ((try? USBMux.listDevices()) ?? []).filter { $0.connectionType == "USB" }
            return usb.first { RemoteControl.normalize($0.udid) == wanted } ?? usb.first
        }.value
        guard connection == .wifi else { return }
        guard let device = found else {
            cableChecked = nil
            setCableNews(.nothing)
            return
        }
        let id = RemoteControl.normalize(device.udid)
        guard id != cableChecked else { return }
        let phone = await Task.detached { () -> (name: String, wifiOn: Bool?)? in
            guard let lockdown = try? Lockdown(device: device) else { return nil }   // not trusted yet, or locked
            defer { lockdown.close() }
            let name = (try? lockdown.value(key: "DeviceName")) as? String
            return (name ?? "your iPhone", lockdown.wifiConnectionsEnabled())
        }.value
        guard connection == .wifi, source != .wifi else { return }
        guard let phone else { setCableNews(.untrusted); return }
        cableChecked = id
        if let known = knownPhone, RemoteControl.normalize(known.udid) != id { stopWireless() }   // a different iPhone
        knownPhone = (device.udid, phone.name)
        if phone.wifiOn == false {
            Log.info("Wi-Fi: the iPhone on the cable has Show this iPhone when on Wi-Fi off")
            setCableNews(.needsWiFiSwitch(udid: device.udid, name: phone.name))
        } else {
            setCableNews(.ready)
            startWireless()
        }
    }

    private func setCableNews(_ news: CableNews) {
        guard news != cableNews else { return }
        cableNews = news
        showWiFiWaiting()
    }

    /// Turns on the phone's "Show this iPhone when on Wi-Fi", over the cable. Only when the user clicks Turn On Wi-Fi.
    private func enableWiFiOnPhone(udid: String) {
        let wanted = RemoteControl.normalize(udid)
        mirror.showEmptyState(symbol: "wifi", title: "Turning on Wi-Fi…", detail: "Keep the cable in for a moment.", busy: true)
        Task.detached { [weak self] in
            var failure: String?
            do {
                guard let device = try USBMux.listDevices().first(where: { $0.connectionType == "USB" && RemoteControl.normalize($0.udid) == wanted }) else {
                    throw NativeError("the iPhone isn't on the cable")
                }
                let lockdown = try Lockdown(device: device)
                defer { lockdown.close() }
                try lockdown.enableWiFiConnections()
                Log.info("Wi-Fi: turned on Show this iPhone when on Wi-Fi (the user clicked Turn On)")
            } catch {
                failure = error.localizedDescription
            }
            let failed = failure
            await MainActor.run { [weak self] in
                guard let self, self.connection == .wifi else { return }
                if let failed {
                    self.cableChecked = nil   // look again
                    self.cableNews = .nothing
                    self.mirror.toast("Couldn't turn on Wi-Fi: \(failed)")
                    self.showWiFiWaiting()
                } else {
                    self.cableNews = .ready
                    self.wifiJustSetUp = true
                    self.stopWireless()   // start over, so it finds the phone straight away
                    self.startWireless()
                    self.showWiFiWaiting()
                }
            }
        }
    }

    // MARK: Cable / Wi-Fi indicator and the Wi-Fi offers

    private func refreshLinkButton() {
        guard linkButton != nil else { return }
        let gray = NSColor(calibratedWhite: 0.85, alpha: 1)
        switch source {
        case .none:
            linkButton.isHidden = true
        case .cable:
            linkButton.isHidden = false
            linkButton.image = NSImage(systemSymbolName: "cable.connector", accessibilityDescription: "Cable")
            linkButton.contentTintColor = gray
            linkButton.toolTip = "On the cable. Click to switch to Wi-Fi."
        case .wifi:
            linkButton.isHidden = false
            let paused = AirDropRadio.shared.isWanted
            linkButton.image = NSImage(systemSymbolName: "wifi", accessibilityDescription: "Wi-Fi")
            linkButton.contentTintColor = paused ? .systemTeal : gray
            linkButton.toolTip = paused
                ? "On Wi-Fi. The AirDrop radio is paused for a smooth picture. Click to turn it back on."
                : "On Wi-Fi. Click to make the picture smoother."
        }
    }

    @objc func linkButtonClicked() {
        switch source {
        case .wifi:
            if AirDropRadio.shared.isWanted { toggleAirDropPause() } else { offerAirDropPause() }
        case .cable:
            askHowToConnect()
        case .none:
            break
        }
    }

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
                            .init(symbol: "arrow.uturn.backward.circle", text: "Turned back on when you plug in, stop or quit. AirDrop and Handoff pause until then."),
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
        refreshLinkButton()
    }

    @objc func toggleAirDropPause() {
        if AirDropRadio.shared.isWanted {
            AirDropRadio.shared.isWanted = false
            mirror.toast("AirDrop radio stays on. The Wi-Fi picture may stutter a little.")
            refreshLinkButton()
        } else {
            offerAirDropPause()
        }
    }

    /// Before the app quits: the phone stops sharing its screen, and the AirDrop radio is back on.
    func prepareToQuit() {
        wireless.stopNow()
        AirDropRadio.shared.resumeBeforeQuit()
    }

    private func refreshControlUI() {
        guard controlButton != nil else { return }
        let state = remote.state
        var (color, tip): (NSColor, String)
        switch state {
        case .off: (color, tip) = (NSColor(calibratedWhite: 0.55, alpha: 1), "Control is off. Click to control the iPhone (⌘K).")
        case .noPhone: (color, tip) = (.systemOrange, "Control: waiting for the iPhone on USB.")
        case .helperNotRunning(let why): (color, tip) = (.systemOrange, "Control isn't running: \(why). Retrying…")
        case .connecting: (color, tip) = (.systemYellow, "Control: connecting…")
        case .ready(let ios):
            let engine = RemoteControl.Engine.current.title
            (color, tip) = (.systemGreen, "Control is on (\(engine) engine\(ios.map { ", iOS \($0)" } ?? "")). Click to turn off (⌘K).")
        case .failed(let m): (color, tip) = (.systemRed, "Control problem: \(m)")
        }
        if installer.isRunning { (color, tip) = (.systemYellow, "Setting up the Python engine: \(installer.currentStep ?? "starting…")") }
        else if remote.helperMissing { tip = "The Python engine isn't set up yet. Click to set it up." }
        controlButton.contentTintColor = color
        controlButton.image = NSImage(systemSymbolName: state == .off ? "hand.tap" : "hand.tap.fill", accessibilityDescription: tip)
        controlButton.toolTip = tip
        for b in phoneButtons { b.alphaValue = state.isReady ? 1 : 0.45 }
        pinButton.image = NSImage(systemSymbolName: keepOnTop ? "pin.fill" : "pin", accessibilityDescription: "Keep on Top")
        pinButton.contentTintColor = keepOnTop ? .controlAccentColor : NSColor(calibratedWhite: 0.85, alpha: 1)
    }

    private func applyKeepOnTop() {
        window?.level = keepOnTop ? .floating : .normal
        if pinButton != nil { refreshControlUI() }
    }

    /// The device's name, and today's date on the phone: an iPhone's status bar has no room for it.
    private func updateTitle() {
        guard let liveName else { return }
        var title = liveName + (source == .wifi ? "  ·  Wi-Fi" : source == .cable ? "  ·  Cable" : "")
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

    // MARK: Actions (also reached from the menu bar)

    @objc func pressHome() { remote.press(.home) }
    @objc func openAppSwitcher() { remote.openAppSwitcher() }
    @objc func volumeUp() { remote.press(.volumeUp) }
    @objc func volumeDown() { remote.press(.volumeDown) }
    @objc func lockPhone() { remote.lockPhone() }
    @objc func reconnect() {
        if connection == .wifi {
            stopWireless()
            cableChecked = nil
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
            remote.setEnabled(controlEnabled, phoneUDID: capture.deviceUniqueID)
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
        alert.messageText = "Turn on Developer Mode on your iPhone"
        alert.informativeText = """
        Touch control uses the iPhone's developer features, which are off until you switch them on:

        1. On the iPhone, open Settings > Privacy & Security.
        2. Scroll to the bottom, tap Developer Mode and turn it on.
        3. Tap Restart. After the restart, unlock the iPhone and tap Turn On.

        Mirrorcord connects by itself once that's done. The picture keeps working in the meantime.
        """
        alert.addButton(withTitle: "OK")
        alert.beginSheetModal(for: window)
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
        let url = desktop.appendingPathComponent("iPhone Screenshot \(formatter.string(from: Date())).png")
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
        alert.informativeText = remote.stats.report()
            + "\n\nTimes are measured on this Mac. \"Tap -> screen changes\" is the full trip: your click goes to the iPhone, "
            + "the iPhone redraws, and the new picture arrives here."
        alert.addButton(withTitle: "OK")
        if let window { alert.beginSheetModal(for: window) } else { alert.runModal() }
    }

    @objc func actualSize() {
        // 1 Mac point = 1 iPhone point (the iPhone screen at 2x is shown at its natural size).
        let video = mirror.videoSize
        sizeWindow(keepLongSide: max(video.width, video.height) / 2)
    }

    func validate(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(toggleKeepOnTop): item.state = keepOnTop ? .on : .off
        case #selector(toggleControl): item.state = controlEnabled ? .on : .off
        case #selector(toggleSound): item.state = soundMuted ? .on : .off
        case #selector(toggleShowClicks): item.state = mirror.showsClicks ? .on : .off
        case #selector(toggleRealStatusBar): item.state = mirror.showsRealStatusBar ? .on : .off
        case #selector(useNativeEngine): item.state = RemoteControl.Engine.current == .native ? .on : .off
        case #selector(usePythonEngine): item.state = RemoteControl.Engine.current == .python ? .on : .off
        case #selector(pressHome), #selector(openAppSwitcher), #selector(volumeUp), #selector(volumeDown), #selector(lockPhone):
            return remote.state.isReady
        case #selector(saveScreenshot), #selector(actualSize):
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
