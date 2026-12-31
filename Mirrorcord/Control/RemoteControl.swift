import AppKit
import Foundation
import QuartzCore

/// Turns window input into iPhone input.
///
/// Ways to reach the phone:
/// - **Native engine (default):** `NativeControl` talks to the iPhone's own CoreDevice input services (Apple's
///   developer disk image) from inside the app, and loads that image itself when it's missing. Nothing to install.
/// - **Python engine (optional):** `helper/mirrorcord_helper.py` (pymobiledevice3) does the same from a Python
///   process. Chosen in Device > Control Engine or on the welcome screen; needs a one-time setup.
/// - **WebDriverAgent:** used only when a WDA address is configured (`defaults write io.github.az-13.Mirrorcord
///   wdaURL http://127.0.0.1:8100`) or built-in USB forwarding is chosen with `wdaURL usb`.
///
/// Lives on the main thread; callbacks come back on the main thread.
@MainActor
final class RemoteControl {
    enum State: Equatable {
        case off
        case noPhone
        /// Phone is connected but the control path isn't running (helper failed, or no WebDriverAgent).
        case helperNotRunning(String)
        case connecting
        case ready(iOS: String?)
        case failed(String)

        var isReady: Bool { if case .ready = self { return true }; return false }
    }

    /// Which code talks to the iPhone. Stored as the `nativeControl` default (true unless the user picked Python).
    enum Engine: String {
        case native, python

        static var current: Engine {
            get { (UserDefaults.standard.object(forKey: "nativeControl") as? Bool ?? true) ? .native : .python }
            set { UserDefaults.standard.set(newValue == .native, forKey: "nativeControl") }
        }
        var title: String { self == .native ? "Native" : "Python" }
    }

    /// Switches engine and reconnects with it at once.
    func use(_ engine: Engine) {
        guard engine != Engine.current else { return }
        Engine.current = engine
        Log.info("control engine: \(engine.rawValue)")
        helperMissing = false
        reportedUnavailable.removeAll()   // the new engine may support gestures the old one couldn't: warn again
        retryNow()
    }

    enum TouchPhase: String { case down, move, up }

    enum Key: Equatable {
        /// Typed key by key, for characters a US keyboard has.
        case text(String)
        /// What the Mac made of several keys (é, @ on a German keyboard, an emoji): it arrives as it is, whatever
        /// keyboard layout the iPhone uses.
        case exact(String)
        /// A single physical key. `text` is what it produced on the Mac (used by the WDA engine, which types Unicode
        /// directly); `usage` is the USB HID usage of the physical key and `shift` whether Shift was held (used by the
        /// native engine, so the iPhone's own layout decides the character — this is what makes Shift+3 → £ on UK).
        case keyStroke(text: String, usage: UInt8, shift: Bool)
        case backspace, forwardDelete, enter, tab, escape, left, right, up, down
    }

    static let wdaPort: UInt16 = 8100
    var onStateChange: ((State) -> Void)?
    var onToast: ((String) -> Void)?
    /// A gesture the active control path genuinely can't perform (as opposed to a transient not-ready state): the
    /// window surfaces a first-class NSAlert, the way iPhone Mirroring shows its "Touch Gestures Unavailable" alert,
    /// rather than only a passing toast.
    var onGestureUnavailable: ((GestureUnavailable) -> Void)?

    /// A touch gesture the active engine can't send. Reported at most once per situation (see `pinchUnavailable`).
    enum GestureUnavailable: Hashable {
        /// Pinch/zoom needs two fingers at once, which only the Native engine sends; the Python engine is active.
        case pinchNeedsNativeEngine
        /// Pinch/zoom needs two fingers at once; the WebDriverAgent control path can't send them.
        case pinchUnsupportedByWDA
    }
    /// Situations already surfaced through `onGestureUnavailable`, so a repeated gesture doesn't stack alerts.
    /// Cleared when the engine changes (see `use(_:)`), since a different engine may support the gesture.
    private var reportedUnavailable: Set<GestureUnavailable> = []

    private(set) var state: State = .off {
        didSet { if state != oldValue { Log.info("control: \(state)"); onStateChange?(state) } }
    }
    let stats = LatencyStats()
    let probe = FrameChangeProbe()

    private var enabled = false
    private var preferred: ScreenDevice?
    /// The one on USB that turned out to be it.
    private var controlled: USBMux.Device?
    /// The one that control works on, or is being started for.
    private var controlUDID: String?
    private var watchTask: Task<Void, Never>?
    private var failures = 0

    // Native / touch helper backend
    private var helper: ControlBackend?
    private var helperStarting = false
    /// Told when it isn't wanted any more: it may be waiting its turn to load the developer tools.
    private var startingControl: NativeControl?
    /// The control that's starting has said something about loading the developer tools.
    private var loadingTools = false
    /// Bumped by `stop()`, so a start that was still under way when control stopped or switched engine is dropped.
    private var generation = 0
    private var touchIsDown = false
    /// A two-finger pinch is on the iPhone (from a trackpad pinch).
    private var pinchIsDown = false

    // WebDriverAgent backend
    private var forwarder: PortForwarder?
    private var client: WDAClient?
    private let deviceID = LockedBox<Int?>(nil)   // read by the forwarder's accept thread
    private var commandTask: Task<Void, Never>?
    private var commands: AsyncStream<Command>.Continuation?
    private var typeBuffer = ""
    private var typeFlush: Task<Void, Never>?
    private var needsSizeRefresh = true

    private enum Command {
        case gesture(Gesture, normalized: Bool)
        case type(String)
        case button(HardwareButton)
        case appSwitcher
        case lock
    }

    /// WebDriverAgent address, if the user chose that path. "usb" = built-in forwarding to port 8100.
    var wdaURL: URL? {
        guard let s = UserDefaults.standard.string(forKey: "wdaURL"), !s.isEmpty else { return nil }
        if s == "usb" { return URL(string: "usb://")! }
        return URL(string: s)
    }
    /// The old WebDriverAgent engine, which gets whole gestures instead of a live finger.
    var usesWDA: Bool { wdaURL != nil }

    init() {
        let stats = self.stats
        probe.onMeasured = { ms in
            stats.record("tap→screen", ms: ms)
            Log.info(String(format: "latency release→screen %.0f ms", ms))
        }
        probe.onFrameInterval = { ms in
            if ms < 1000 { stats.record("frame interval", ms: ms) }
        }
    }

    // MARK: Lifecycle

    /// True when the touch helper isn't installed yet (a fresh download): the window then offers the one-time setup.
    private(set) var helperMissing = false
    var onHelperMissing: (() -> Void)?
    /// The Python engine's one-time setup is running: don't start the helper until it ends (`retryNow` then).
    var setupRunning = false
    /// Called once (until the helper next connects) when the iPhone's Developer Mode is off.
    var onDeveloperModeOff: (() -> Void)?
    private var toldAboutDeveloperMode = false
    /// The iPhone's iOS is too old for control: said once, and not tried again until it's unplugged or control restarts.
    private var tooOld: (udid: String, why: String)?

    /// The Wi-Fi device the picture uses, when the iPhone is mirrored over Wi-Fi (nil otherwise). Control over Wi-Fi
    /// always uses the native engine, sharing that device's tunnel.
    var wirelessDevice: (() -> NativeDevice?)?
    /// Wi-Fi was chosen: control goes over Wi-Fi even when the cable is plugged in (it may only be charging).
    var wirelessOnly = false

    /// The picture's Wi-Fi device appeared or went away: check at once instead of at the next poll.
    func wirelessDeviceChanged() {
        guard enabled else { return }
        if let helper {
            guard let onWiFi = (helper as? NativeControl)?.wirelessDevice else { return }   // the cable's stays
            if onWiFi === wirelessDevice?() { return }   // already on this connection
        }
        stop()
        start()
    }

    /// Try again right away, e.g. after the helper was just installed.
    func retryNow() {
        guard enabled else { return }
        stop()
        start()
    }

    func setEnabled(_ on: Bool, phoneUDID: String?) {
        setEnabled(on, screen: phoneUDID.map { ScreenDevice(uniqueID: $0) })
    }

    /// `screen`: the device in the picture, over the cable.
    func setEnabled(_ on: Bool, screen: ScreenDevice?) {
        let old = preferred
        preferred = screen
        let same = old?.uniqueID == screen?.uniqueID
        // The picture has come: it can tell now which device it is, or that control went to another one before.
        let again = same && old != screen && controlled.map { screen?.canBe($0) == false } ?? true
        if !same || again { controlled = nil }
        guard on != enabled else {
            if on, again { stop(); start() }
            // Another device's picture: control may still be on the last one. This finds out right away.
            if on, !same { Task { await checkConnection() } }
            return
        }
        enabled = on
        if on { start() } else { stop() }
    }

    /// Call when the mirrored video changes size (the phone rotated), so touches map to the new orientation.
    func screenGeometryChanged(landscape: Bool) {
        needsSizeRefresh = true
        pictureIsLandscape = landscape
        orientationTries = 6
        askOrientation()
    }

    private var pictureIsLandscape = false
    /// The picture can turn without changing shape: from one landscape to the other, and an iPad any way up.
    var turnsUnnoticed = false
    private var orientationTries = 0
    private var orientationRetry: Task<Void, Never>?

    private func askOrientation() {
        orientationRetry?.cancel()
        helper?.send(["op": "display"], kind: "display")
    }

    /// Right after it turns, the iPhone can still give the old answer. One that doesn't fit the picture's shape is asked
    /// for again, for about 3 seconds.
    private func orientationReplied(_ reply: [String: Any]) {
        let turn = reply["orientation"] as? String
        if let turn, ["rot90", "rot270"].contains(turn) == pictureIsLandscape { orientationTries = 0; return }
        guard orientationTries > 0 else { return }
        orientationTries -= 1
        if orientationTries == 0 {
            Log.error("control: the iPhone says \(turn ?? reply["error"] as? String ?? "nothing") while its picture is \(pictureIsLandscape ? "landscape" : "portrait")")
            return
        }
        orientationRetry = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            self?.helper?.send(["op": "display"], kind: "display")
        }
    }

    private func start() {
        failures = 0
        if usesWDA { startWDACommandLoop() }
        watchTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.checkConnection()
                if self.state.isReady, self.turnsUnnoticed, !self.touchIsDown, !self.pinchIsDown { self.askOrientation() }
                let wait: UInt64 = self.state.isReady ? 5 : (self.failures > 3 ? 20 : 3)
                try? await Task.sleep(nanoseconds: wait * 1_000_000_000)
            }
        }
    }

    private func stop() {
        watchTask?.cancel(); watchTask = nil
        commands?.finish(); commands = nil
        commandTask?.cancel(); commandTask = nil
        forwarder?.stop(); forwarder = nil
        client = nil
        helper?.onExit = nil
        helper?.stop(); helper = nil
        startingControl?.stop(); startingControl = nil
        helperStarting = false
        tooOld = nil
        generation += 1
        state = .off
    }

    /// Finds the phone on USB, then makes sure the chosen control path is up.
    private func checkConnection() async {
        let known = controlled?.udid, screen = preferred, onlyWiFi = wirelessOnly
        // The device that's on screen, and no other one that's plugged in too: clicks on the picture mustn't land there.
        // Once it's known it stays that one, whatever else gets plugged in.
        let found = await Task.detached { () -> USBMux.Device? in
            guard !onlyWiFi else { return nil }
            let usb = ((try? USBMux.listDevices()) ?? []).filter { $0.connectionType == "USB" }
            if let same = usb.first(where: { $0.udid == known }) { return same }
            return screen == nil ? usb.first : screen?.find(among: usb)
        }.value
        guard screen == preferred, !Task.isCancelled, enabled else { return }   // meanwhile it's known better, or off
        if screen != nil, let found { controlled = found }
        guard let device = found else {
            if let wireless = wirelessDevice?(), !wireless.tunnel.isClosed, !usesWDA {
                if restarts(for: wireless.lockdown.udid) { return }
                await checkHelper(udid: wireless.lockdown.udid, wireless: wireless)
                return
            }
            if helper != nil { helper?.onExit = nil; helper?.stop(); helper = nil }
            tooOld = nil
            state = .noPhone
            return
        }
        if restarts(for: device.udid) { return }
        if let native = helper as? NativeControl, native.wirelessDevice != nil {
            // The cable is back: control moves to it.
            helper?.onExit = nil; helper?.stop(); helper = nil
        }
        deviceID.value = device.deviceID
        if usesWDA { await checkWDA() } else { await checkHelper(udid: device.udid) }
    }

    /// True when control was on another device than the one on screen now: its clicks must not go there, so control starts
    /// anew.
    private func restarts(for udid: String) -> Bool {
        let last = controlUDID
        controlUDID = Self.normalize(udid)
        guard last != nil, last != controlUDID, helper != nil || helperStarting || client != nil else { return false }
        stop()
        start()
        return true
    }

    nonisolated static func normalize(_ udid: String) -> String {
        udid.replacingOccurrences(of: "-", with: "").lowercased()
    }

    // MARK: Native / touch helper backend

    private func checkHelper(udid: String, wireless: NativeDevice? = nil) async {
        if let helper, helper.isRunning {
            let onDevice = (helper as? NativeControl)?.wirelessDevice
            if onDevice === wireless { if !state.isReady { state = .ready(iOS: nil) }; return }
            helper.onExit = nil; helper.stop(); self.helper = nil   // the connection changed under it
        }
        guard !helperStarting else { return }
        if let tooOld, tooOld.udid == udid { return }
        if setupRunning, Engine.current == .python { return }
        helperStarting = true
        state = .connecting
        let startedIn = generation
        var candidates: [ControlBackend] = wireless.map { [NativeControl(sharedDevice: $0)] }
            ?? (Engine.current == .native ? [NativeControl()] : [TouchHelper()])
        while !candidates.isEmpty {
            let helper = candidates.removeFirst()
            helper.onReply = { [weak self] kind, ms, reply in self?.helperReplied(kind: kind, ms: ms, reply: reply) }
            loadingTools = false
            startingControl = helper as? NativeControl
            (helper as? NativeControl)?.onStatus = { [weak self] text in
                guard let self, self.generation == startedIn else { return }   // control was turned off meanwhile
                self.loadingTools = true
                self.onToast?(text)
            }
            helper.onExit = { [weak self] reason in
                guard let self, self.helper === helper else { return }
                self.helper = nil
                self.touchIsDown = false
                self.pinchIsDown = false
                self.failures += 1
                if self.enabled { self.state = .helperNotRunning(Self.friendly(reason)) }
            }
            do {
                try await helper.start(udid: udid)
                guard generation == startedIn else { helper.stop(); return }   // stopped or switched meanwhile
                startingControl = nil
                guard enabled else { helper.stop(); helperStarting = false; return }
                self.helper = helper
                failures = 0
                helperMissing = false
                toldAboutDeveloperMode = false
                state = .ready(iOS: nil)
                Log.info("control: using \(helper is NativeControl ? "native control" : "the Python touch helper")\(wireless != nil ? " over Wi-Fi" : "")")
                onToast?("Control ready: click to tap, drag to swipe, type to type")
                helperStarting = false
                return
            } catch {
                helper.onExit = nil
                helper.stop()
                guard generation == startedIn else { return }   // stopped or switched meanwhile: not ours to report
                startingControl = nil
                if error.localizedDescription.hasPrefix("TOOOLD ") {
                    let why = Self.friendly(error.localizedDescription)
                    Log.error("control: \(why)")
                    if enabled {
                        tooOld = (udid, why)
                        state = .failed(why)
                        hintNotReady()
                    }
                    break
                }
                let final = error.localizedDescription.hasPrefix("DEVMODE")
                    || ((error as? TouchHelper.HelperError)?.notInstalled ?? false)
                if !candidates.isEmpty, !final, wireless == nil, TouchHelper.locate() != nil {
                    Log.error("native control failed (\(error.localizedDescription)); trying the Python touch helper")
                    continue
                }
                failures += 1
                Log.error("touch control failed: \(error.localizedDescription)")
                let missing = (error as? TouchHelper.HelperError)?.notInstalled ?? false
                if enabled { state = .helperNotRunning(Self.friendly(error.localizedDescription)) }
                // "Loading Apple's developer tools" was the last thing said: say how that ended, or it looks stuck.
                if loadingTools, enabled, !error.localizedDescription.hasPrefix("DEVMODE") { hintNotReady() }
                if missing, !helperMissing { helperMissing = true; onHelperMissing?() }
                if !missing { helperMissing = false }
                if error.localizedDescription.hasPrefix("DEVMODE"), enabled, !toldAboutDeveloperMode {
                    toldAboutDeveloperMode = true
                    onDeveloperModeOff?()
                }
                break
            }
        }
        helperStarting = false
    }

    private func helperReplied(kind: String, ms: Double, reply: [String: Any]) {
        if kind == "display" { orientationReplied(reply); return }
        if reply["ok"] as? Bool == false {
            let message = reply["error"] as? String ?? "unknown error"
            Log.error("helper \(kind) failed: \(message)")
            onToast?("The iPhone didn't take that: \(Self.friendly(message))")
            return
        }
        if let skipped = reply["skipped"] as? String, !skipped.isEmpty {
            onToast?("Couldn't type \"\(skipped)\" directly. Use ⌘V to send it through the iPhone's clipboard.")
        }
        stats.record(kind, ms: ms)
    }

    /// Turns tool errors into something a person can act on.
    static func friendly(_ raw: String) -> String {
        if raw.hasPrefix("TOOOLD ") { return String(raw.dropFirst(7)) }
        let s = raw.lowercased()
        if s.contains("developer mode") { return "turn on Developer Mode on the iPhone (Settings > Privacy & Security)" }
        if s.contains("locked") || s.contains("passcode") { return "unlock the iPhone" }
        if s.contains("not installed") { return raw }
        if s.contains("no device") || s.contains("connectionfailed") || s.contains("not found") { return "the iPhone isn't reachable over USB; replug the cable" }
        return raw.count > 140 ? String(raw.prefix(140)) + "…" : raw
    }

    private func helperSend(_ message: [String: Any], kind: String?) {
        guard state.isReady, let helper else { hintNotReady(); return }
        helper.send(message, kind: kind)
    }

    // MARK: Input from the window (main thread)

    /// Live finger: down / move / up as the mouse does it. Only the touch helper can stream touches.
    func liveTouch(_ phase: TouchPhase, atNormalized p: CGPoint) {
        guard !usesWDA else { return }
        switch phase {
        case .down:
            guard state.isReady else { hintNotReady(); return }
            guard !pinchIsDown else { return }
            touchIsDown = true
            helperSend(["op": "down", "x": p.x, "y": p.y], kind: "touch")
        case .move:
            guard touchIsDown else { return }
            helper?.send(["op": "move", "x": p.x, "y": p.y])
        case .up:
            guard touchIsDown else { return }
            touchIsDown = false
            probe.arm()   // iPhone buttons act when the finger lifts, so time from the release
            helper?.send(["op": "up", "x": p.x, "y": p.y], kind: "touch")
        }
    }

    /// Whether a trackpad pinch can become a two-finger pinch on the iPhone: only the native engine sends two fingers.
    var canPinch: Bool { !usesWDA && helper is NativeControl }

    /// Two live fingers, `a` and `b`, normalized like `liveTouch`. Pinching them apart zooms in.
    func livePinch(_ phase: TouchPhase, _ a: CGPoint, _ b: CGPoint) {
        guard canPinch else { return }
        let message: [String: Any] = ["op": phase.rawValue, "x": a.x, "y": a.y, "x2": b.x, "y2": b.y]
        switch phase {
        case .down:
            guard state.isReady else { hintNotReady(); return }
            guard !touchIsDown else { return }
            pinchIsDown = true
            helperSend(message, kind: "touch")
        case .move:
            guard pinchIsDown else { return }
            helper?.send(message)
        case .up:
            guard pinchIsDown else { return }
            pinchIsDown = false
            helper?.send(message, kind: "touch")
        }
    }

    /// A double tap, for the trackpad's smart zoom (two-finger double-tap): apps zoom in and out on a double tap.
    func doubleTap(atNormalized point: CGPoint) {
        guard !usesWDA else { return }
        let p = [point.x, point.y]
        helperSend(["op": "path", "points": [p + [0], p + [0.04]]], kind: "tap")
        helperSend(["op": "path", "points": [p + [0.05], p + [0.09]]], kind: "tap")
    }

    /// The same mouse gesture, classified once the button is released. Only WebDriverAgent needs this.
    func mouseGestureEnded(_ gesture: Gesture) {
        guard usesWDA else { return }
        enqueue(.gesture(gesture, normalized: true))
    }

    /// `point` is normalized to the visible iPhone screen: (0,0) top-left, (1,1) bottom-right.
    func tap(atNormalized point: CGPoint) {
        if usesWDA { enqueue(.gesture(.tap(x: point.x, y: point.y), normalized: true)); return }
        helperSend(["op": "path", "points": [[point.x, point.y, 0], [point.x, point.y, 0.05]]], kind: "tap")
    }

    func longPress(atNormalized point: CGPoint, seconds: Double) {
        if usesWDA { enqueue(.gesture(.longPress(x: point.x, y: point.y, seconds: seconds), normalized: true)); return }
        helperSend(["op": "path", "points": [[point.x, point.y, 0], [point.x, point.y, seconds]]], kind: "long press")
    }

    func drag(normalizedPath: [TouchSample]) {
        let path = Self.simplify(normalizedPath)
        if usesWDA { enqueue(.gesture(.drag(path: path), normalized: true)); return }
        helperSend(["op": "path", "points": path.map { [$0.x, $0.y, $0.t] }], kind: "swipe")
    }

    func key(_ key: Key) {
        if usesWDA {
            switch key {
            case .text(let s), .exact(let s): type(s)
            case .keyStroke(let s, _, _): type(s)
            case .backspace: type("\u{8}")
            case .forwardDelete: type("\u{7F}")
            case .enter: type("\n")
            case .tab: type("\t")
            case .escape, .left, .right, .up, .down: break
            }
            return
        }
        switch key {
        case .text(let s): helperSend(["op": "type", "text": s], kind: "type")
        case .exact(let s): helperSend(["op": "type", "text": s, "exact": true], kind: "type")
        case .keyStroke(_, let usage, let shift): helperSend(["op": "typekey", "usage": Int(usage), "shift": shift], kind: "type")
        case .backspace: helperSend(["op": "key", "name": "backspace"], kind: "type")
        case .forwardDelete: break
        case .enter: helperSend(["op": "key", "name": "enter"], kind: "type")
        case .tab: helperSend(["op": "key", "name": "tab"], kind: "type")
        case .escape: helperSend(["op": "key", "name": "escape"], kind: "type")
        case .left: helperSend(["op": "key", "name": "left"], kind: "type")
        case .right: helperSend(["op": "key", "name": "right"], kind: "type")
        case .up: helperSend(["op": "key", "name": "up"], kind: "type")
        case .down: helperSend(["op": "key", "name": "down"], kind: "type")
        }
    }

    /// ⌘V: pasted on the iPhone too, never typed key by key. Typed keys turn into other characters when the iPhone's
    /// keyboard layout isn't the US one, and a line break would send a chat message halfway.
    func paste(_ text: String) { key(.exact(text)) }

    func press(_ button: HardwareButton) {
        if usesWDA { enqueue(.button(button)); return }
        helperSend(["op": "button", "name": button.rawValue], kind: "button")
    }

    /// App Switcher (iPhone Mirroring's ⌘2): two quick Home presses, which iOS turns into the switcher on
    /// both Home-button and Face ID devices (iPad included). A bottom-edge swipe with a dwell also opens it,
    /// but iOS animates the current app shrinking first, so the button uses the native double-press instead.
    func openAppSwitcher(hasHomeButton: Bool) {
        guard usesWDA || state.isReady else { hintNotReady(); return }
        if usesWDA { enqueue(.appSwitcher); return }
        helperSend(["op": "doubleHome"], kind: "button")
    }

    /// Spotlight (iPhone Mirroring's ⌘3): to the Home Screen, then a swipe down from the middle.
    func openSpotlight() {
        guard usesWDA || state.isReady else { hintNotReady(); return }
        press(.home)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
            self?.drag(normalizedPath: [TouchSample(x: 0.5, y: 0.32, t: 0), TouchSample(x: 0.5, y: 0.42, t: 0.08),
                                        TouchSample(x: 0.5, y: 0.58, t: 0.22)])
        }
    }

    /// Control Center (iPhone Mirroring's ⌘4): up from the bottom edge on a phone with a Home button, down from the
    /// top right corner on one without.
    func openControlCenter(hasHomeButton: Bool) {
        guard usesWDA || state.isReady else { hintNotReady(); return }
        let path = hasHomeButton
            ? [TouchSample(x: 0.5, y: 0.997, t: 0), TouchSample(x: 0.5, y: 0.9, t: 0.06), TouchSample(x: 0.5, y: 0.55, t: 0.3)]
            : [TouchSample(x: 0.9, y: 0.004, t: 0), TouchSample(x: 0.9, y: 0.1, t: 0.06), TouchSample(x: 0.9, y: 0.45, t: 0.3)]
        drag(normalizedPath: path)
    }

    func lockPhone() {
        if usesWDA { enqueue(.lock); return }
        helperSend(["op": "button", "name": "lock"], kind: "button")
    }

    private func hintNotReady() {
        switch state {
        case .off: onToast?("Control is off. Turn it on with the hand button above the picture, or Device > Control iPhone.")
        case .noPhone: onToast?("Plug the iPhone in, or wait for it on Wi-Fi, to control it.")
        case .helperNotRunning(let why): onToast?("Control isn't running: \(why)")
        case .connecting: onToast?("Still connecting to the iPhone…")
        case .failed(let message): onToast?("Control problem: \(message)")
        case .ready: break
        }
    }

    /// The window tried to send a two-finger pinch but `canPinch` is false. If control just isn't ready yet, that's a
    /// minor not-ready hint — reuse the `hintNotReady` toast path. If control IS ready but the active engine can't
    /// send two fingers, that's a genuine capability limit — surface it once as a first-class alert.
    func pinchUnavailable() {
        guard state.isReady else { hintNotReady(); return }
        let reason: GestureUnavailable = usesWDA ? .pinchUnsupportedByWDA : .pinchNeedsNativeEngine
        guard reportedUnavailable.insert(reason).inserted else { return }
        Log.info("pinch gesture unavailable: \(reason)")
        onGestureUnavailable?(reason)
    }

    // MARK: WebDriverAgent backend

    private func checkWDA() async {
        guard let configured = wdaURL else { return }
        let url: URL
        if configured.scheme == "usb" {
            if forwarder == nil {
                let box = deviceID
                let fwd = PortForwarder(remotePort: Self.wdaPort) { box.value }
                do { try fwd.start(preferredPort: Self.wdaPort) } catch {
                    state = .failed(error.localizedDescription); return
                }
                forwarder = fwd
            }
            url = URL(string: "http://127.0.0.1:\(forwarder!.localPort)")!
        } else {
            url = configured
        }
        if client == nil || client?.baseURL != url { client = WDAClient(baseURL: url) }
        guard let client else { return }
        do {
            let status = try await client.status(timeout: 2.5)
            if !state.isReady {
                state = .connecting
                let size = try await client.openSession()
                needsSizeRefresh = false
                Log.info("WDA session open, iPhone screen \(Int(size.width))x\(Int(size.height)) pt, iOS \(status.iosVersion ?? "?")")
                state = .ready(iOS: status.iosVersion)
                onToast?("Control ready (WebDriverAgent)")
            }
        } catch {
            failures += 1
            Log.info("WDA not reachable: \(error.localizedDescription)")
            guard enabled else { return }
            state = .helperNotRunning("WebDriverAgent isn't answering on the iPhone")
        }
    }

    private func startWDACommandLoop() {
        let (stream, continuation) = AsyncStream<Command>.makeStream(bufferingPolicy: .unbounded)
        commands = continuation
        commandTask = Task { [weak self] in
            for await command in stream {
                guard let self else { return }
                await self.run(command)
            }
        }
    }

    private func type(_ text: String) {
        guard state.isReady else { hintNotReady(); return }
        typeBuffer += text
        typeFlush?.cancel()
        if typeBuffer.count >= 24 { flushTyping(); return }
        // Small debounce so a burst of keys goes out as one request.
        typeFlush = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 35_000_000)
            guard !Task.isCancelled else { return }
            self?.flushTyping()
        }
    }

    private func flushTyping() {
        typeFlush?.cancel(); typeFlush = nil
        guard !typeBuffer.isEmpty else { return }
        let text = typeBuffer
        typeBuffer = ""
        commands?.yield(.type(text))
    }

    private func enqueue(_ command: Command) {
        guard state.isReady, let commands else { hintNotReady(); return }
        flushTyping()
        commands.yield(command)
    }

    private func run(_ command: Command) async {
        guard let client else { return }
        do {
            if needsSizeRefresh {
                needsSizeRefresh = false
                try await client.refreshScreenSize()
            }
            let size = await client.screenSize
            let start = CACurrentMediaTime()
            let kind: String
            switch command {
            case let .gesture(gesture, normalized):
                let g = normalized ? Self.scale(gesture, to: size) : gesture
                if case .tap = g { probe.arm() }
                try await client.perform(g)
                switch g {
                case .tap: kind = "tap"
                case .longPress: kind = "long press"
                case .drag: kind = "swipe"
                }
            case .type(let text):
                try await client.type(text)
                kind = "type"
            case .button(let button):
                try await client.press(button)
                kind = "button"
            case .appSwitcher:
                try await client.appSwitcher()
                kind = "button"
            case .lock:
                try await client.lock()
                kind = "button"
            }
            let ms = (CACurrentMediaTime() - start) * 1000
            stats.record(kind, ms: ms)
            Log.info(String(format: "latency %@ %.0f ms", kind, ms))
        } catch {
            Log.error("command failed: \(error.localizedDescription)")
            onToast?("The iPhone didn't take that: \(error.localizedDescription)")
            if (error as? URLError) != nil { state = .helperNotRunning("WebDriverAgent stopped answering") }
        }
    }

    // MARK: Geometry helpers (pure, unit-tested by tools/selftest.swift)

    nonisolated static func scale(_ gesture: Gesture, to size: CGSize) -> Gesture {
        let w = Double(size.width), h = Double(size.height)
        func cx(_ v: Double) -> Double { min(max(v, 0), 1) * w }
        func cy(_ v: Double) -> Double { min(max(v, 0), 1) * h }
        switch gesture {
        case let .tap(x, y): return .tap(x: cx(x), y: cy(y))
        case let .longPress(x, y, s): return .longPress(x: cx(x), y: cy(y), seconds: s)
        case let .drag(path): return .drag(path: path.map { TouchSample(x: cx($0.x), y: cy($0.y), t: $0.t) })
        }
    }

    /// Keeps a drag's shape and timing but caps it at ~40 points so the request stays small.
    nonisolated static func simplify(_ path: [TouchSample], maxPoints: Int = 40) -> [TouchSample] {
        guard path.count > 2 else { return path }
        var kept: [TouchSample] = [path[0]]
        for sample in path.dropFirst().dropLast() {
            let last = kept[kept.count - 1]
            // Skip samples that barely moved (normalized units; ~0.5% of the screen) unless time passed (a pause).
            if hypot(sample.x - last.x, sample.y - last.y) < 0.005 && sample.t - last.t < 0.12 { continue }
            kept.append(sample)
        }
        kept.append(path[path.count - 1])
        if kept.count > maxPoints {
            let step = Double(kept.count - 1) / Double(maxPoints - 1)
            kept = (0..<maxPoints).map { kept[min(kept.count - 1, Int((Double($0) * step).rounded()))] }
        }
        return kept
    }
}

/// A value shared with a background thread.
final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T
    init(_ value: T) { stored = value }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
    func modify(_ change: (inout T) -> Void) { lock.lock(); change(&stored); lock.unlock() }
}
