import AppKit
import CoreImage
import CoreMedia
import QuartzCore

/// Mirrors the iPhone over Wi-Fi while no cable is connected: finds it, opens the tunnel, runs the picture, and
/// reconnects when the link drops. The window controller starts it when the cable goes away and stops it when the
/// cable comes back. All callbacks arrive on the main queue, except `onSampleBuffer` and `onFrame`.
final class WirelessSession {
    enum State: Equatable {
        case off
        case searching(name: String)
        case notFound(name: String)
        /// This Mac has no pairing with the phone (it was never plugged in here, or the pairing was reset).
        case needsCable(name: String)
        case connecting(name: String)
        case live(name: String)
        case failed(name: String, message: String)
    }

    var onStateChange: ((State) -> Void)?
    /// Size of the picture in pixels; changes when the phone rotates.
    var onVideoSizeChange: ((CGSize) -> Void)?
    /// The Wi-Fi device for control (nil when there is none). Main queue.
    var onDeviceChange: ((NativeDevice?) -> Void)?
    /// Each frame to show, on a decoder thread.
    var onSampleBuffer: ((CMSampleBuffer) -> Void)?
    /// Each frame with its arrival time, on a decoder thread (latency measurement).
    var onFrame: ((CFTimeInterval, CVPixelBuffer) -> Void)?
    /// Asked before each frame is decoded, on the tunnel thread: false = don't show it (power saving).
    var wantsFrame: (() -> Bool)?
    /// Progress while the developer disk image loads over Wi-Fi.
    var onStatus: ((String) -> Void)?

    private(set) var state: State = .off {
        didSet { if state != oldValue { let s = state; DispatchQueue.main.async { self.onStateChange?(s) } } }
    }
    /// The Wi-Fi device while connected, for control.
    var device: NativeDevice? { lock.lock(); defer { lock.unlock() }; return currentDevice }

    private let lock = NSLock()
    private var running = false
    private var generation = 0
    private var video: WiFiVideo?
    private var currentDevice: NativeDevice?
    private var latest: CVPixelBuffer?
    private var size: CGSize = .zero
    private var gotFrame = false
    private let queue = DispatchQueue(label: "io.github.az-13.mirrorcord.wifi", qos: .userInitiated)
    private lazy var ciContext = CIContext(options: [.useSoftwareRenderer: false])

    var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }

    /// Starts looking for the phone with this UDID (as usbmuxd spells it) and mirroring it. `name`: for messages.
    func start(udid: String, name: String) {
        lock.lock()
        guard !running else { lock.unlock(); return }
        running = true
        generation += 1
        let mine = generation
        lock.unlock()
        state = .searching(name: name)
        Log.info("Wi-Fi: looking for the iPhone")
        queue.async { [weak self] in self?.loop(udid: udid, name: name, generation: mine) }
    }

    /// Stops the picture and closes the connection. Returns at once; the phone is told on a background queue.
    func stop() {
        lock.lock()
        guard running else { lock.unlock(); return }
        running = false
        generation += 1
        let video = self.video, device = currentDevice
        self.video = nil; currentDevice = nil; latest = nil; gotFrame = false; size = .zero
        lock.unlock()
        state = .off
        DispatchQueue.main.async { self.onDeviceChange?(nil) }
        Log.info("Wi-Fi: stopped")
        DispatchQueue.global(qos: .userInitiated).async {
            video?.stop()
            device?.close()
        }
    }

    /// For app quit: stops the picture on the phone before the process goes (blocks up to a few seconds).
    func stopNow() {
        lock.lock()
        running = false
        generation += 1
        let video = self.video, device = currentDevice
        self.video = nil; currentDevice = nil
        lock.unlock()
        video?.stop()
        device?.close()
    }

    private func current(_ generation: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return running && self.generation == generation
    }

    // MARK: Connect, watch, reconnect (on `queue`)

    private func loop(udid: String, name: String, generation: Int) {
        var misses = 0
        var tooOld: State?
        while current(generation) {
            var pause: TimeInterval?
            do {
                try runOnce(udid: udid, name: name, generation: generation)
                misses = 0
            } catch {
                guard current(generation) else { return }
                let text = error.localizedDescription
                misses += 1
                if text.hasPrefix("NOPAIR") {
                    if misses == 1 { Log.info("Wi-Fi: \(text)") }
                    state = .needsCable(name: name)
                } else if text.hasPrefix("DEVMODE") {
                    state = .failed(name: name, message: "Developer Mode is off on the iPhone. Plug it in to turn it on.")
                } else if text.hasPrefix("TOOOLD ") {
                    Log.info("Wi-Fi: \(text)")
                    let failed = State.failed(name: name, message: String(text.dropFirst(7)))
                    state = failed
                    tooOld = failed
                    pause = 60
                } else if case .live = state {
                    Log.info("Wi-Fi: \(text); reconnecting")
                    state = .connecting(name: name)
                    misses = 0
                } else {
                    if !text.hasPrefix("NOTFOUND") { Log.error("Wi-Fi: \(text)") }
                    // A phone that's too old for this is still that when it's asleep the next time.
                    if misses >= 2, state != tooOld { state = .notFound(name: name) }
                }
            }
            // Quick retries at first, then every few seconds.
            let wait = pause ?? (misses <= 1 ? 0.5 : misses <= 5 ? 3.0 : 6.0)
            let until = Date().addingTimeInterval(wait)
            while Date() < until && current(generation) { Thread.sleep(forTimeInterval: 0.2) }
        }
    }

    /// One connection, from finding the phone to the link dropping. Throws why it ended (or couldn't start).
    private func runOnce(udid: String, name: String, generation: Int) throws {
        let started = CACurrentMediaTime()
        let lockdown = try WiFiFinder.connect(udid: udid)
        guard current(generation) else { lockdown.close(); return }
        if let problem = (try? lockdown.system())?.wifiProblem {
            lockdown.close()
            throw NativeError("TOOOLD \(problem)")
        }
        state = .connecting(name: name)
        let found = CACurrentMediaTime()
        // The screen's size in pixels: the video is padded to multiples of 16 and doesn't say by how much.
        let screen = (try? lockdown.value(domain: "com.apple.mobile.iTunes")) as? [String: Any]
        let screenSize = (screen?["ScreenWidth"] as? Int).flatMap { w in
            (screen?["ScreenHeight"] as? Int).map { CGSize(width: w, height: $0) }
        }
        let device = try NativeDevice(lockdown: lockdown)
        guard current(generation) else { device.close(); return }
        if !device.has(VirtualKeyboard.displayServiceName) {
            // The developer disk image isn't loaded (the phone restarted): load it over Wi-Fi.
            Log.info("Wi-Fi: the developer disk image isn't loaded; loading it")
            let say: (String) -> Void = { [weak self] text in
                Log.info("Wi-Fi: \(text)")
                DispatchQueue.main.async { self?.onStatus?(text) }
            }
            let waits = !DeveloperImage.loading.try()
            if waits {
                say("Still loading Apple's developer tools. Keep the iPhone unlocked.")   // control was at it, over the cable
                DeveloperImage.loading.lock()
            }
            defer { DeveloperImage.loading.unlock() }
            guard current(generation) else { device.close(); return }
            do {
                if waits { try device.rediscover() }
                if !device.has(VirtualKeyboard.displayServiceName) { try DeveloperImage.mount(device, status: say) }
                for _ in 1...5 {
                    try device.rediscover()
                    if device.has(VirtualKeyboard.displayServiceName) { break }
                    Thread.sleep(forTimeInterval: 1)
                }
            } catch {
                device.close()
                throw error
            }
            guard device.has(VirtualKeyboard.displayServiceName) else {
                device.close()
                throw NativeError("the iPhone doesn't offer its screen over Wi-Fi yet")
            }
        }
        let tunnelUp = CACurrentMediaTime()
        lock.lock(); gotFrame = false; lock.unlock()   // a late frame of the last picture may have set it
        let video: WiFiVideo
        do { video = try WiFiVideo(device: device, screenSize: screenSize) } catch { device.close(); throw error }
        // Until the first picture, every frame is decoded, even with the window out of sight: frames skipped while
        // hidden would look like no picture at all, and the watchdog would drop a link that works.
        video.wantsFrame = { [weak self] in
            guard let self else { return true }
            return !self.gotFrameNow() || (self.wantsFrame?() ?? true)
        }
        video.onFrame = { [weak self] sample, image, arrived in
            self?.frame(sample, image, arrived: arrived, name: name, generation: generation)
        }
        lock.lock()
        let keep = running && self.generation == generation
        if keep { self.video = video; currentDevice = device }
        lock.unlock()
        guard keep else { video.stop(); device.close(); return }
        Log.info(String(format: "Wi-Fi: found in %.2fs, tunnel in %.2fs (%@), picture started in %.2fs", found - started,
                        tunnelUp - found, device.timings.map { String(format: "%@ %.2f", $0.0, $0.1) }.joined(separator: ", "),
                        CACurrentMediaTime() - tunnelUp))
        DispatchQueue.main.async { if self.current(generation) { self.onDeviceChange?(device) } }

        // Watch the link. The phone sends something many times a second while the stream runs (video, a side stream,
        // reports), even with a still screen: silence means the link is gone.
        var reason = "stopped"
        while current(generation) {
            Thread.sleep(forTimeInterval: 0.5)
            let now = CACurrentMediaTime()
            if device.tunnel.isClosed { reason = "the connection closed"; break }
            if now - device.tunnel.lastReceived > 5 { reason = "nothing arrived for 5 s"; break }
            if !gotFrameNow(), now - video.startedAt > 12 { reason = "no picture 12 s after starting"; break }
        }
        lock.lock()
        let ours = self.video === video
        if ours { self.video = nil; currentDevice = nil; gotFrame = false }
        lock.unlock()
        // When stop() took them, it closes them (stopping the phone's stream first, over the still-open link).
        guard ours else { return }
        video.stop()
        device.close()
        guard current(generation) else { return }
        DispatchQueue.main.async { if self.current(generation) { self.onDeviceChange?(nil) } }
        throw NativeError("the Wi-Fi link dropped (\(reason))")
    }

    private func gotFrameNow() -> Bool { lock.lock(); defer { lock.unlock() }; return gotFrame }

    // MARK: Frames (decoder threads)

    private func frame(_ sample: CMSampleBuffer, _ image: CVPixelBuffer, arrived: CFTimeInterval, name: String, generation: Int) {
        let newSize = CGSize(width: CVPixelBufferGetWidth(image), height: CVPixelBufferGetHeight(image))
        lock.lock()
        guard running, self.generation == generation else { lock.unlock(); return }   // still being decoded at stop()
        latest = image
        let first = !gotFrame
        gotFrame = true
        let sizeChanged = newSize != size
        if sizeChanged { size = newSize }
        lock.unlock()
        onSampleBuffer?(sample)
        onFrame?(arrived, image)
        if sizeChanged {
            DispatchQueue.main.async { self.onVideoSizeChange?(newSize) }
        }
        if first {
            Log.info("Wi-Fi: first picture")
            state = .live(name: name)
        }
    }

    /// Full-resolution image of the latest frame, or nil if nothing has arrived yet.
    func snapshot() -> CGImage? {
        lock.lock(); let buffer = latest; lock.unlock()
        guard let buffer else { return nil }
        let image = CIImage(cvPixelBuffer: buffer)
        return ciContext.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
    }

    /// A fresh lockdown connection to the phone over Wi-Fi (for the battery and clock), or nil.
    func openLockdown() -> Lockdown? {
        guard let device = self.device else { return nil }
        return try? Lockdown(link: device.lockdown.link, udid: device.lockdown.udid, pairRecord: device.lockdown.pairRecord)
    }
}
