import Foundation
import QuartzCore

/// What RemoteControl needs from a way of driving the iPhone: the native one below, or the Python touch helper.
/// Messages are the helper's JSON protocol (see helper/pocketpane_helper.py).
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

/// Drives the iPhone from inside Pocketpane, no helper process: see Pocketpane/Native.
///
/// Touches, swipes, buttons, rotation and the clipboard are native. Two things still lean on the optional Python
/// helper when it is installed: typing (its keyboard needs a screen stream that isn't native yet) and loading Apple's
/// developer disk image after the iPhone restarts.
final class NativeControl: ControlBackend {
    var onExit: ((String) -> Void)?
    var onReply: ((String, Double, [String: Any]) -> Void)?
    private(set) var isRunning = false

    private let queue = DispatchQueue(label: "app.pocketpane.native", qos: .userInteractive)
    private let lock = NSLock()
    private var device: NativeDevice?
    private var hid: IndigoHID?
    private var pasteboard: Pasteboard?
    private var orientation = "rot0"
    private var pendingMove: [String: Any]?
    private var stopped = false

    // Typing, through the Python helper until the keyboard is native.
    private var typist: TouchHelper?
    private var typistStarting = false
    private var typingBacklog: [([String: Any], String?, CFTimeInterval)] = []
    private var udid: String?

    func start(udid: String?) async throws {
        self.udid = udid
        let started = CACurrentMediaTime()
        try await Task.detached(priority: .userInitiated) { [self] in try self.connect(udid: udid) }.value
        Log.info(String(format: "native control ready in %.2fs (%@)", CACurrentMediaTime() - started, orientation))
        isRunning = true
    }

    private func connect(udid: String?) throws {
        var device = try NativeDevice(udid: udid, revealDeveloperMode: true)
        var ready = false
        defer { if !ready { device.close() } }
        if !device.has(IndigoHID.serviceName) {
            // The developer disk image isn't mounted (the iPhone restarted, or it's the first time).
            device.close()
            guard let paths = TouchHelper.locate() else {
                throw TouchHelper.HelperError(message: "touch control needs a one-time setup to load Apple's developer tools onto the iPhone. Click the hand button to set it up", notInstalled: true)
            }
            Log.info("native control: developer disk image not mounted; mounting it with the helper")
            try Self.mountDeveloperImage(paths)
            device = try NativeDevice(udid: udid, revealDeveloperMode: true)
        }
        let hid = try IndigoHID(device: device)
        let orientation = (try? CoreDevice.orientation(device)) ?? "rot0"
        lock.lock()
        self.device = device
        self.hid = hid
        self.orientation = orientation
        lock.unlock()
        ready = true
        device.tunnel.onClose { [weak self] reason in self?.lost("the iPhone disconnected (\(reason))") }
    }

    /// Mounting needs Apple's signing server and the image itself; pymobiledevice3 knows how. Up to a minute.
    private static func mountDeveloperImage(_ paths: TouchHelper.Paths) throws {
        let process = Process()
        process.executableURL = paths.python.deletingLastPathComponent().appendingPathComponent("pymobiledevice3")
        process.arguments = ["mounter", "auto-mount"]
        process.environment = ["HOME": paths.home.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try? FileManager.default.createDirectory(at: paths.home, withIntermediateDirectories: true)
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NativeError("could not load the developer disk image: " + String(decoding: output.suffix(300), as: UTF8.self))
        }
    }

    func stop() {
        lock.lock()
        stopped = true
        let device = self.device, hid = self.hid, pasteboard = self.pasteboard, typist = self.typist
        self.device = nil; self.hid = nil; self.pasteboard = nil; self.typist = nil
        lock.unlock()
        isRunning = false
        typist?.onExit = nil
        typist?.stop()
        queue.async {
            hid?.close()
            pasteboard?.close()
            device?.close()
        }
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
            self.typist?.onExit = nil
            self.typist?.stop()
            self.onExit?(reason)
        }
    }

    // MARK: Messages

    func send(_ message: [String: Any], kind: String? = nil) {
        let op = message["op"] as? String ?? ""
        let sent = CACurrentMediaTime()
        if op == "type" || op == "key" { type(message, kind: kind, sent: sent); return }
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
        queue.async { [self] in perform(message, kind: kind, sent: sent) }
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
        switch op {
        case "down", "move", "up":
            try touch(hid, op, message["x"], message["y"])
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
        case "doubleHome":   // the App Switcher on iPhones with a Home button
            try press(hid, "home", hold: 0.03)
            Thread.sleep(forTimeInterval: 0.06)
            try press(hid, "home", hold: 0.03)
        case "copy":
            lock.lock(); var pasteboard = self.pasteboard; lock.unlock()
            if pasteboard == nil {
                pasteboard = try Pasteboard(device: device)
                lock.lock(); self.pasteboard = pasteboard; lock.unlock()
            }
            try pasteboard!.setText(message["text"] as? String ?? "")
        case "display":
            let now = try CoreDevice.orientation(device)
            lock.lock(); orientation = now; lock.unlock()
            return ["orientation": now]
        case "ping":
            break
        default:
            throw NativeError("unknown op \(op)")
        }
        return nil
    }

    private func touch(_ hid: IndigoHID, _ op: String, _ x: Any?, _ y: Any?) throws {
        guard let u = (x as? Double) ?? (x as? NSNumber)?.doubleValue, let v = (y as? Double) ?? (y as? NSNumber)?.doubleValue else {
            throw NativeError("touch without a position")
        }
        lock.lock(); let rotation = orientation; lock.unlock()
        let (px, py) = Self.toPanel(u, v, rotation)
        try hid.touch(op == "down" ? .down : op == "up" ? .up : .move, x: px, y: py)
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

    // MARK: Typing through the Python helper (for now)

    private func type(_ message: [String: Any], kind: String?, sent: CFTimeInterval) {
        DispatchQueue.main.async { [self] in
            if let typist, typist.isRunning { typist.send(message, kind: kind); return }
            guard TouchHelper.locate() != nil else {
                if let kind {
                    onReply?(kind, 0, ["ok": false, "error": "typing still needs the one-time setup (hand button > Set Up). Taps, swipes and buttons work without it"])
                }
                return
            }
            typingBacklog.append((message, kind, sent))
            guard !typistStarting else { return }
            typistStarting = true
            let helper = TouchHelper()
            helper.onReply = { [weak self] kind, ms, reply in self?.onReply?(kind, ms, reply) }
            helper.onExit = { [weak self] reason in
                guard let self, self.typist === helper else { return }
                self.typist = nil
                Log.info("typing helper stopped: \(reason)")
            }
            Task { @MainActor in
                do {
                    try await helper.start(udid: self.udid)
                    self.typist = helper
                    for (m, k, _) in self.typingBacklog { helper.send(m, kind: k) }
                } catch {
                    for (_, k, _) in self.typingBacklog {
                        if let k { self.onReply?(k, 0, ["ok": false, "error": "typing isn't available: \(error.localizedDescription)"]) }
                    }
                }
                self.typingBacklog.removeAll()
                self.typistStarting = false
            }
        }
    }
}
