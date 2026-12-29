import Foundation
import QuartzCore

/// What RemoteControl needs from a way of driving the iPhone: the native one below, or the Python touch helper.
/// Messages are the helper's JSON protocol (see helper/mirrorcord_helper.py).
protocol ControlBackend: AnyObject {
    /// Called on the main queue when the backend stops working, with the reason.
    var onExit: ((String) -> Void)? { get set }
    /// Called on the main queue for every reply: (kind, round-trip ms, reply).
    var onReply: ((String, Double, [String: Any]) -> Void)? { get set }
    var isRunning: Bool { get }
    func start(udid: String?) async throws
    func stop()
    func send(_ message: [String: Any], kind: String?)
}

extension ControlBackend {
    func send(_ message: [String: Any]) { send(message, kind: nil) }
}

extension TouchHelper: ControlBackend {}

/// Drives the iPhone from inside Mirrorcord, no helper process: see Mirrorcord/Native.
///
/// Everything is native: touches, swipes, buttons, typing, rotation, the clipboard, and loading Apple's developer disk
/// image after the iPhone restarts.
final class NativeControl: ControlBackend {
    var onExit: ((String) -> Void)?
    var onReply: ((String, Double, [String: Any]) -> Void)?
    /// Progress lines worth showing while starting (loading the developer disk image takes a while). Main queue.
    var onStatus: ((String) -> Void)?
    private(set) var isRunning = false

    private let queue = DispatchQueue(label: "io.github.az-13.mirrorcord.native", qos: .userInteractive)
    private let lock = NSLock()
    private var device: NativeDevice?
    private var hid: IndigoHID?
    private var pasteboard: Pasteboard?
    private var orientation = "rot0"
    /// The one the finger that's down started with: a turn mustn't make it jump. Only used on `queue`.
    private var touchRotation = "rot0"
    private let orientationQueue = DispatchQueue(label: "io.github.az-13.mirrorcord.native.orientation", qos: .userInitiated)
    private var touchEdge: UInt64 = 0
    private var pendingMove: [String: Any]?
    private var stopped = false

    /// The keyboard needs a screen stream running on the iPhone (it shows as screen sharing and blocks the phone's
    /// camera and microphone), so it is opened on the first key and closed this long after the last one.
    static let keyboardIdleSeconds: TimeInterval = 20
    private var keyboard: VirtualKeyboard?
    private var keyboardGeneration = 0
    /// Counts keys typed with Shift, to tell when a run of capitals is over. Only used on `queue`.
    private var shiftedKeys = 0
    /// The keyboard's connections, opened ahead of time on `warmQueue` so they never hold up touches.
    private var spareKeyboard: VirtualKeyboard.Connections?
    private let warmQueue = DispatchQueue(label: "io.github.az-13.mirrorcord.native.keyboard-prep", qos: .userInitiated)
    private var quitObserver: NSObjectProtocol?
    /// Over Wi-Fi: the device the picture already uses. Control shares its tunnel and leaves it open on stop, and
    /// the picture's screen stream is what lets keys through, so the keyboard starts no stream of its own.
    private let sharedDevice: NativeDevice?

    init(sharedDevice: NativeDevice? = nil) {
        self.sharedDevice = sharedDevice
    }

    /// The Wi-Fi device this control runs on, if any.
    var wirelessDevice: NativeDevice? { sharedDevice }

    func start(udid: String?) async throws {
        let started = CACurrentMediaTime()
        try await Task.detached(priority: .userInitiated) { [self] in try self.connect(udid: udid) }.value
        // The iPhone can go, or control can be turned off, while it's still connecting: nobody would hear of it later.
        guard !lock.withLock({ stopped }) else { throw NativeError("the iPhone disconnected, or control was turned off") }
        Log.info(String(format: "native control ready in %.2fs (%@)", CACurrentMediaTime() - started, orientation))
        isRunning = true
        // On quit, stop the keyboard's screen stream before the process goes (a stream left running keeps the iPhone
        // "shared" until the next connection stops it).
        quitObserver = NotificationCenter.default.addObserver(forName: Notification.Name("NSApplicationWillTerminateNotification"),
                                                              object: nil, queue: nil) { [weak self] _ in self?.closeKeyboardNow() }
    }

    private func connect(udid: String?) throws {
        if let shared = sharedDevice {
            guard !shared.tunnel.isClosed else { throw NativeError("the Wi-Fi connection closed") }
            guard shared.has(IndigoHID.serviceName) else {
                throw NativeError("the iPhone doesn't offer touch input over Wi-Fi yet")
            }
            let hid = try IndigoHID(device: shared)
            let orientation = (try? CoreDevice.orientation(shared)) ?? "rot0"
            lock.lock()
            device = shared
            self.hid = hid
            self.orientation = orientation
            lock.unlock()
            shared.tunnel.onClose { [weak self] reason in self?.lost("the Wi-Fi connection dropped (\(reason))") }
            prepareKeyboard(shared)
            return
        }
        var device = try NativeDevice(udid: udid, revealDeveloperMode: true)
        var ready = false
        defer { if !ready { device.close() } }
        var loads = false
        defer { if loads { DeveloperImage.loading.unlock() } }
        if !device.has(IndigoHID.serviceName) {
            // The developer disk image isn't loaded: the first time, after an iOS update, or (iOS 17–26) after a restart.
            let started = CACurrentMediaTime()
            let say: (String) -> Void = { [weak self] text in
                Log.info("native control: \(text)")
                DispatchQueue.main.async { self?.onStatus?(text) }
            }
            // A busy iPhone can take minutes, and a message fades after a few seconds.
            let ticker = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
            ticker.schedule(deadline: .now() + 20, repeating: 20)
            ticker.setEventHandler {
                say("Still loading Apple's developer tools (\(Int(CACurrentMediaTime() - started)) s). Keep the iPhone unlocked.")
            }
            ticker.resume()
            defer { ticker.cancel() }
            loads = DeveloperImage.loading.try()
            if !loads {
                say("Still loading Apple's developer tools. Keep the iPhone unlocked.")   // an earlier start is at it
                DeveloperImage.loading.lock()
                loads = true
                lock.lock(); let cancelled = stopped; lock.unlock()
                guard !cancelled else { throw NativeError("control was turned off") }
                device.close()
                device = try NativeDevice(udid: udid, revealDeveloperMode: true)   // its list of services is from before
            }
            if !device.has(IndigoHID.serviceName) { try loadDeveloperImage(&device, udid: udid, say: say) }
        }
        VirtualKeyboard.stopLeftoverStream(device)
        let hid = try IndigoHID(device: device)
        let orientation = (try? CoreDevice.orientation(device)) ?? "rot0"
        lock.lock()
        self.device = device
        self.hid = hid
        self.orientation = orientation
        lock.unlock()
        ready = true
        device.tunnel.onClose { [weak self] reason in self?.lost("the iPhone disconnected (\(reason))") }
        prepareKeyboard(device)
    }

    /// Loads the developer disk image and leaves `device` as a new connection that offers touch input.
    private func loadDeveloperImage(_ device: inout NativeDevice, udid: String?, say: @escaping (String) -> Void) throws {
        Log.info("native control: the developer disk image isn't loaded; loading it")
        let started = CACurrentMediaTime()
        try DeveloperImage.mount(device, reconnect: { try NativeDevice(udid: udid, revealDeveloperMode: true) }, status: say)
        Log.info(String(format: "native control: developer disk image loaded in %.1fs", CACurrentMediaTime() - started))
        device.close()
        // Its services are listed only to a new discovery handshake, and can take a moment to start.
        for attempt in 1...5 {
            device = try NativeDevice(udid: udid, revealDeveloperMode: true)
            if device.has(IndigoHID.serviceName) { return }
            device.close()
            if attempt < 5 { Thread.sleep(forTimeInterval: 1) }
        }
        throw NativeError("the developer tools loaded, but the iPhone doesn't offer touch input yet. Unplug it and plug it back in")
    }

    /// Opens the keyboard's two connections in the background, so the first key waits only for the iPhone.
    private func prepareKeyboard(_ device: NativeDevice) {
        warmQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let wanted = self.device === device && !self.stopped && !(self.spareKeyboard?.isOpen ?? false)
            self.lock.unlock()
            guard wanted, let spare = try? VirtualKeyboard.Connections.open(device) else { return }
            self.lock.lock()
            let keep = self.device === device && !self.stopped
            let old = keep ? self.spareKeyboard : nil
            if keep { self.spareKeyboard = spare }
            self.lock.unlock()
            old?.close()
            if !keep { spare.close() }
        }
    }

    func stop() {
        lock.lock()
        stopped = true
        let device = self.device, hid = self.hid, pasteboard = self.pasteboard, keyboard = self.keyboard
        let spare = self.spareKeyboard
        self.device = nil; self.hid = nil; self.pasteboard = nil; self.keyboard = nil; self.spareKeyboard = nil
        let ownsDevice = sharedDevice == nil
        lock.unlock()
        isRunning = false
        if let quitObserver { NotificationCenter.default.removeObserver(quitObserver) }
        queue.async {
            keyboard?.close()
            spare?.close()
            hid?.close()
            pasteboard?.close()
            if ownsDevice { device?.close() }
        }
    }

    /// Blocking: for app quit, when there is no time to queue.
    private func closeKeyboardNow() {
        lock.lock(); let keyboard = self.keyboard; self.keyboard = nil; lock.unlock()
        keyboard?.close()
    }

    private func lost(_ reason: String) {
        lock.lock()
        let first = !stopped
        stopped = true
        lock.unlock()
        guard first else { return }
        Log.info("native control stopped: \(reason)")
        DispatchQueue.main.async {
            self.isRunning = false
            self.onExit?(reason)
        }
    }

    // MARK: Messages

    func send(_ message: [String: Any], kind: String? = nil) {
        let op = message["op"] as? String ?? ""
        let sent = CACurrentMediaTime()
        if op == "move" && kind == nil {
            // A fast drag must never build a backlog: only the newest waiting move is sent.
            lock.lock()
            let alreadyQueued = pendingMove != nil
            pendingMove = message
            lock.unlock()
            if alreadyQueued { return }
            queue.async { [self] in
                lock.lock(); let latest = pendingMove; pendingMove = nil; lock.unlock()
                if let latest { perform(latest, kind: nil, sent: sent) }
            }
            return
        }
        if op == "display" {   // not on `queue`: a slow answer mustn't hold up touches
            orientationQueue.async { [self] in readOrientation(kind: kind, sent: sent) }
            return
        }
        queue.async { [self] in perform(message, kind: kind, sent: sent) }
    }

    private func readOrientation(kind: String?, sent: CFTimeInterval) {
        var reply: [String: Any]
        do {
            lock.lock(); let device = self.device; lock.unlock()
            guard let device else { throw NativeError("control is not connected") }
            let now = try CoreDevice.orientation(device)
            lock.lock(); let old = orientation; orientation = now; lock.unlock()
            if now != old { Log.info("native control: the screen turned from \(old) to \(now)") }
            reply = ["ok": true, "orientation": now]
        } catch {
            reply = ["ok": false, "error": "\(error)"]
        }
        guard let kind else { return }
        let ms = (CACurrentMediaTime() - sent) * 1000
        DispatchQueue.main.async { self.onReply?(kind, ms, reply) }
    }

    private func perform(_ message: [String: Any], kind: String?, sent: CFTimeInterval) {
        var reply: [String: Any] = ["ok": true]
        do {
            try ensureInput()
            do {
                if let extra = try handle(message) { reply.merge(extra) { $1 } }
            } catch where Self.isSingleEvent(message) {
                // The input connection dropped between the check and the send: one fresh try.
                try ensureInput(force: true)
                if let extra = try handle(message) { reply.merge(extra) { $1 } }
            }
        } catch {
            Log.error("native \(message["op"] ?? "?") failed: \(error)")
            reply = ["ok": false, "error": "\(error)"]
            lock.lock(); let tunnelDown = device?.tunnel.isClosed ?? true; lock.unlock()
            if tunnelDown { lost("the iPhone disconnected") }
        }
        guard let kind else { return }
        let ms = (CACurrentMediaTime() - sent) * 1000
        DispatchQueue.main.async { self.onReply?(kind, ms, reply) }
    }

    /// Reopens the touch service if the iPhone dropped it (the tunnel itself is still up). Runs on `queue`.
    private func ensureInput(force: Bool = false) throws {
        lock.lock(); let hid = self.hid, device = self.device; lock.unlock()
        guard let device, !device.tunnel.isClosed else { return }
        if let hid, hid.isOpen, !force { return }
        Log.info("native control: reopening the touch service")
        hid?.close()
        let fresh = try IndigoHID(device: device)
        lock.lock(); self.hid = fresh; lock.unlock()
    }

    /// Messages that are safe to send again whole: nothing of them reached the phone if the first send failed.
    private static func isSingleEvent(_ message: [String: Any]) -> Bool {
        ["down", "move", "up", "button"].contains(message["op"] as? String ?? "")
    }

    /// Runs on `queue`.
    private func handle(_ message: [String: Any]) throws -> [String: Any]? {
        lock.lock(); let hid = self.hid, device = self.device; lock.unlock()
        guard let hid, let device else { throw NativeError("control is not connected") }
        let op = message["op"] as? String ?? ""
        // Shift stays down between the capitals of a run; anything else lets go of it first.
        if op != "typekey" || message["shift"] as? Bool != true { releaseShift() }
        switch op {
        case "down", "move", "up":
            try touch(hid, op, message["x"], message["y"], second: (message["x2"], message["y2"]))
        case "path":
            guard let points = message["points"] as? [[Double]], let last = points.last, last.count >= 2 else {
                throw NativeError("bad path")
            }
            let start = CACurrentMediaTime()
            for (i, p) in points.enumerated() where p.count >= 3 {
                let delay = start + p[2] - CACurrentMediaTime()
                if delay > 0 { Thread.sleep(forTimeInterval: delay) }
                try touch(hid, i == 0 ? "down" : "move", p[0], p[1])
            }
            try touch(hid, "up", last[0], last[1])
        case "button":
            guard let name = message["name"] as? String else { throw NativeError("which button?") }
            try press(hid, name, hold: message["hold"] as? Double ?? 0.05)
        case "doubleHome":   // App Switcher, on every model. Paced like a finger: buttons get no reply, so a press
                             // iOS ignored for being too short would fail without a trace.
            try press(hid, "home", hold: 0.03)
            Thread.sleep(forTimeInterval: 0.06)
            try press(hid, "home", hold: 0.03)
        case "copy":
            try ensurePasteboard(device).setText(message["text"] as? String ?? "")
        case "type":
            let keyboard = try openKeyboard(device)
            let text = message["text"] as? String ?? ""
            if message["exact"] as? Bool == true {
                try pasteViaClipboard(text, device: device, keyboard: keyboard)
                break
            }
            // ASCII characters are typed on the virtual keyboard; characters with no US-layout key (é, €, emoji) are
            // sent through the iPhone's clipboard and pasted with ⌘V, like iPhone Mirroring's non-ASCII input. A run of
            // consecutive non-ASCII characters is pasted in one go; interleaved order with typed text is preserved.
            var pasteRun = ""
            func flushPaste() throws {
                guard !pasteRun.isEmpty else { return }
                try keyboard.releaseShift()
                try pasteViaClipboard(pasteRun, device: device, keyboard: keyboard)
                pasteRun = ""
            }
            for character in text {
                if let (usage, shift) = VirtualKeyboard.usage(for: character) {
                    try flushPaste()
                    if shift {
                        try keyboard.pressShifted(usage)
                    } else {
                        try keyboard.releaseShift()
                        try keyboard.press([usage])
                    }
                } else {
                    try keyboard.releaseShift()
                    pasteRun.append(character)
                }
            }
            try keyboard.releaseShift()
            try flushPaste()
        case "typekey":
            // One physical key press (usage + optional Shift). The iPhone applies its OWN keyboard layout, so a UK
            // Mac's Shift+3 lands as £, not #. Keys with no usage (option-made characters, emoji) come via "type".
            let keyboard = try openKeyboard(device)
            let usage = UInt8(truncatingIfNeeded: (message["usage"] as? Int) ?? (message["usage"] as? NSNumber)?.intValue ?? 0)
            let shift = (message["shift"] as? Bool) ?? ((message["shift"] as? NSNumber)?.boolValue ?? false)
            if usage != 0 {
                if shift {
                    try keyboard.pressShifted(usage)
                    shiftedKeys += 1
                    let run = shiftedKeys
                    queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in   // no other capital follows
                        if let self, self.shiftedKeys == run { self.releaseShift() }
                    }
                } else {
                    try keyboard.press([usage])
                }
            }
        case "key":
            guard let usage = VirtualKeyboard.namedKeys[message["name"] as? String ?? ""] else { throw NativeError("unknown key") }
            try openKeyboard(device).press([usage])
        case "ping":
            break
        default:
            throw NativeError("unknown op \(op)")
        }
        return nil
    }

    /// `second`: the other finger of a pinch, when the message has one (`x2`, `y2`).
    private func touch(_ hid: IndigoHID, _ op: String, _ x: Any?, _ y: Any?, second: (Any?, Any?) = (nil, nil)) throws {
        func number(_ value: Any?) -> Double? { (value as? Double) ?? (value as? NSNumber)?.doubleValue }
        guard let u = number(x), let v = number(y) else { throw NativeError("touch without a position") }
        if op == "down" { lock.lock(); touchRotation = orientation; lock.unlock() }
        let rotation = touchRotation
        let (px, py) = Self.toPanel(u, v, rotation)
        var other: (x: Double, y: Double)?
        if let u2 = number(second.0), let v2 = number(second.1) {
            let (qx, qy) = Self.toPanel(u2, v2, rotation)
            other = (qx, qy)
        }
        let edge: UInt64
        if op == "down" {
            edge = other == nil ? Self.startingEdge(x: px, y: py) : 0   // a pinch is never an edge swipe
            touchEdge = edge
        } else {
            edge = touchEdge
        }
        try hid.touch(op == "down" ? .down : op == "up" ? .up : .move, x: px, y: py, second: other, edge: edge)
        if op == "up" { touchEdge = 0 }
    }

    /// The Indigo edge flag for a contact that starts on a panel edge. A drag from an edge is a system gesture
    /// only when the contact carries its edge (e.g. bottom-edge swipe-and-hold for the App Switcher).
    static func startingEdge(x: Double, y: Double) -> UInt64 {
        let inset = 0.005
        if y <= inset { return 1 }              // top
        if y >= 1 - inset { return 3 }          // bottom
        if x <= inset { return 2 }              // left
        if x >= 1 - inset { return 4 }          // right
        return 0
    }

    private func press(_ hid: IndigoHID, _ name: String, hold: Double) throws {
        try hid.button(name, down: true)
        Thread.sleep(forTimeInterval: hold)
        try hid.button(name, down: false)
    }

    /// A point on the picture as shown (u right, v down) on the panel's native portrait axes: the video rotates with
    /// the interface, the touch panel doesn't.
    static func toPanel(_ u: Double, _ v: Double, _ rotation: String) -> (Double, Double) {
        let u = min(max(u, 0), 1), v = min(max(v, 0), 1)
        switch rotation {
        case "rot90": return (v, 1 - u)
        case "rot180": return (1 - u, 1 - v)
        case "rot270": return (1 - v, u)
        default: return (u, v)
        }
    }

    // MARK: Keyboard

    /// The iPhone clipboard connection, opened once and kept for the session. Runs on `queue`.
    private func ensurePasteboard(_ device: NativeDevice) throws -> Pasteboard {
        lock.lock(); var pb = self.pasteboard; lock.unlock()
        if pb?.isOpen != true {
            pb?.close()
            pb = try Pasteboard(device: device)
            lock.lock(); self.pasteboard = pb; lock.unlock()
        }
        return pb!
    }

    /// A character the US HID layout can't type (é, €, emoji): put it on the iPhone's clipboard and paste it with a
    /// synthesized ⌘V, the way iPhone Mirroring handles non-ASCII input. Runs on `queue`; keyboard must be open.
    private func pasteViaClipboard(_ text: String, device: NativeDevice, keyboard: VirtualKeyboard) throws {
        let pasteboard = try ensurePasteboard(device)
        try pasteboard.setText(text)
        Thread.sleep(forTimeInterval: 0.05)   // let the iPhone accept the SET before ⌘V reads the clipboard
        try keyboard.send([VirtualKeyboard.leftCommand])
        Thread.sleep(forTimeInterval: 0.03)
        try keyboard.press([VirtualKeyboard.leftCommand, VirtualKeyboard.keyV])
    }

    /// Lets go of the Shift held on the iPhone, if it is. Runs on `queue`.
    private func releaseShift() {
        lock.lock(); let keyboard = self.keyboard; lock.unlock()
        try? keyboard?.releaseShift()
    }

    /// The open keyboard, opening one if needed, and (re)arms the idle close. Runs on `queue`.
    private func openKeyboard(_ device: NativeDevice) throws -> VirtualKeyboard {
        lock.lock(); var keyboard = self.keyboard; lock.unlock()
        if keyboard == nil || !keyboard!.isOpen {
            keyboard?.close()
            let started = CACurrentMediaTime()
            lock.lock(); let spare = spareKeyboard; spareKeyboard = nil; lock.unlock()
            keyboard = try VirtualKeyboard(device: device, connections: spare, startsStream: sharedDevice == nil)
            let steps = keyboard!.timings.map { String(format: "%@ %.2f", $0.0, $0.1) }.joined(separator: ", ")
            Log.info(String(format: "native keyboard ready in %.2fs (%@, then settling)", CACurrentMediaTime() - started, steps))
            lock.lock(); self.keyboard = keyboard; lock.unlock()
        }
        lock.lock(); keyboardGeneration += 1; let generation = keyboardGeneration; lock.unlock()
        queue.asyncAfter(deadline: .now() + Self.keyboardIdleSeconds) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let idle = self.keyboardGeneration == generation ? self.keyboard : nil
            if idle != nil { self.keyboard = nil }
            self.lock.unlock()
            if let idle {
                idle.close()
                Log.info("native keyboard closed after \(Int(Self.keyboardIdleSeconds))s without typing")
                self.prepareKeyboard(device)
            }
        }
        return keyboard!
    }
}
