// Mirrorcord Wi-Fi test: a native viewer for pymobiledevice3's screen-stream server. It decodes the stream with
// VideoToolbox, the way Mirrorcord would, shows it, and prints smoothness and load once a second.
// Usage: wviewer [base URL, default http://127.0.0.1:8080] [seconds, default 0 = until closed] [headless]
// WV_CODEC=h264: read wifi_stream.py's H.264 relay. WV_CONTROL=<server URL>: clicks, drags, trackpad scrolls and
// typing go to the phone through that server's /touch, /key and /button, and the window reconnects by itself.
import AppKit
import CoreImage
import CoreMedia
import QuartzCore
import VideoToolbox

let args = CommandLine.arguments
let base = args.count > 1 ? args[1] : "http://127.0.0.1:8080"
let runFor = args.count > 2 ? Double(args[2]) ?? 0 : 0
let headless = args.count > 3 && args[3] == "headless"   // decode and measure only: no window, no Dock icon
let h264 = ProcessInfo.processInfo.environment["WV_CODEC"] == "h264"   // the H.264 relay of wifi_stream.py
let controlBase = ProcessInfo.processInfo.environment["WV_CONTROL"]       // e.g. http://127.0.0.1:8080
let snapshotPath = ProcessInfo.processInfo.environment["WV_SNAPSHOT"]   // write the first picture there as PNG, to look at
let syncDecode = ProcessInfo.processInfo.environment["WV_SYNC"] != nil   // the old one-frame-at-a-time decoding, to compare
let reconnects = controlBase != nil || ProcessInfo.processInfo.environment["WV_RECONNECT"] != nil
setvbuf(stdout, nil, _IOLBF, 0)

func now() -> Double { CACurrentMediaTime() }
func cpuSeconds() -> Double {
    var r = rusage()
    getrusage(RUSAGE_SELF, &r)
    return Double(r.ru_utime.tv_sec) + Double(r.ru_utime.tv_usec) / 1e6 + Double(r.ru_stime.tv_sec) + Double(r.ru_stime.tv_usec) / 1e6
}
func pct(_ xs: [Double], _ p: Double) -> Double {
    guard !xs.isEmpty else { return 0 }
    let s = xs.sorted()
    return s[min(s.count - 1, Int(Double(s.count - 1) * p))]
}

/// The NAL units of a 4-byte-length-prefixed access unit.
func nalUnits(_ d: Data) -> [Data] {
    var out: [Data] = []
    var i = d.startIndex
    while i + 4 <= d.endIndex {
        let n = Int(d[i]) << 24 | Int(d[i + 1]) << 16 | Int(d[i + 2]) << 8 | Int(d[i + 3])
        i += 4
        guard n > 0, i + n <= d.endIndex else { break }
        out.append(d.subdata(in: i ..< i + n))
        i += n
    }
    return out
}
func nalType(_ n: Data) -> Int { h264 ? Int(n[n.startIndex] & 0x1F) : Int(n[n.startIndex] >> 1) & 0x3F }
/// NAL types of the parameter sets: SPS 7 and PPS 8 for H.264; VPS 32, SPS 33 and PPS 34 for HEVC.
let parameterSetTypes = h264 ? 7 ... 8 : 32 ... 34

/// VPS (32), SPS (33) and PPS (34) from an hvcC record.
func parameterSets(hvcC d: Data) -> [Int: Data] {
    var out: [Int: Data] = [:]
    let b = [UInt8](d)
    guard b.count > 23 else { return out }
    var i = 22
    let arrays = Int(b[i]); i += 1
    for _ in 0 ..< arrays {
        guard i + 3 <= b.count else { break }
        let type = Int(b[i] & 0x3F), count = Int(b[i + 1]) << 8 | Int(b[i + 2]); i += 3
        for _ in 0 ..< count {
            guard i + 2 <= b.count else { break }
            let n = Int(b[i]) << 8 | Int(b[i + 1]); i += 2
            guard i + n <= b.count else { break }
            if out[type] == nil { out[type] = Data(b[i ..< i + n]) }
            i += n
        }
    }
    return out
}

func makeFormat(_ ps: [Int: Data]) -> CMVideoFormatDescription? {
    if h264 {
        guard let s = ps[7], let p = ps[8] else { return nil }
        let sets = [[UInt8](s), [UInt8](p)]
        var fd: CMVideoFormatDescription?
        let status = sets[0].withUnsafeBufferPointer { a in
            sets[1].withUnsafeBufferPointer { b -> OSStatus in
                let ptrs = [a.baseAddress!, b.baseAddress!]
                let sizes = [a.count, b.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: nil, parameterSetCount: 2, parameterSetPointers: ptrs, parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4, formatDescriptionOut: &fd)
            }
        }
        if status != noErr { print("format error \(status)") }
        return fd
    }
    guard let v = ps[32], let s = ps[33], let p = ps[34] else { return nil }
    let sets = [[UInt8](v), [UInt8](s), [UInt8](p)]
    var fd: CMVideoFormatDescription?
    let status = sets[0].withUnsafeBufferPointer { a in
        sets[1].withUnsafeBufferPointer { b in
            sets[2].withUnsafeBufferPointer { c -> OSStatus in
                let ptrs = [a.baseAddress!, b.baseAddress!, c.baseAddress!]
                let sizes = [a.count, b.count, c.count]
                return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: nil, parameterSetCount: 3, parameterSetPointers: ptrs, parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &fd)
            }
        }
    }
    if status != noErr { print("format error \(status)") }
    return fd
}

final class Viewer: NSObject, URLSessionDataDelegate {
    let layer: CALayer
    let queue: OperationQueue = { let q = OperationQueue(); q.maxConcurrentOperationCount = 1; return q }()
    var buf = Data()
    var ps: [Int: Data] = [:]
    var format: CMVideoFormatDescription?
    var session: VTDecompressionSession?
    var displaySize: (Int, Int)?
    var shownBuffer: CVPixelBuffer?
    var printedSize = false
    var printedDecoder = false
    var http: URLSession?
    var connected = false
    var onStatus: ((String) -> Void)?
    var onAspect: ((CGFloat) -> Void)?
    var inputCounts: (() -> (Int, Int))?

    // Stats for the current second, and for the whole run (only seconds with motion count there).
    var frames = 0, bytes = 0, keys = 0, errors = 0
    var gaps: [Double] = [], decodes: [Double] = [], lags: [Double] = []   // lag: arrival in the viewer -> picture ready
    var lastArrival = 0.0
    var decodeSeq = 0, shownSeq = 0
    var tick = now(), cpu0 = cpuSeconds(), started = now()
    var runLags: [Double] = []
    var runGaps: [Double] = [], runDecodes: [Double] = [], runCPU: [Double] = [], runFPS: [Double] = [], runMbps: [Double] = []
    var runStalls = 0, runErrors = 0

    init(layer: CALayer) { self.layer = layer }

    func start() {
        print("hardware decode on this Mac: HEVC \(VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)),"
              + " H.264 \(VTIsHardwareDecodeSupported(kCMVideoCodecType_H264)); decoding \(h264 ? "H.264" : "HEVC")")
        http = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: queue)
        connect()
        // Common modes: keep reporting while a window is dragged or a menu is open.
        RunLoop.main.add(Timer(timeInterval: 1, repeats: true) { _ in self.queue.addOperation { self.report() } }, forMode: .common)
    }

    func connect() { http?.dataTask(with: URL(string: base + "/stream.bin")!).resume() }

    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        connected = true
        let arrived = now()
        buf.append(data)
        func complete(_ d: Data) -> Int? {   // length of the first whole message in d, if there is one
            guard d.count >= 5 else { return nil }
            let s = d.startIndex
            let len = Int(d[s]) << 24 | Int(d[s + 1]) << 16 | Int(d[s + 2]) << 8 | Int(d[s + 3])
            return d.count >= 4 + len ? len : nil
        }
        while let len = complete(buf) {
            let s = buf.startIndex
            let type = buf[s + 4]
            let payload = buf.subdata(in: s + 5 ..< s + 4 + len)
            buf = buf.subdata(in: s + 4 + len ..< buf.endIndex)
            // After a Wi-Fi hiccup frames arrive in a burst: decode them all (each needs the one before), but only the
            // newest needs to reach the screen.
            handle(type, payload, arrived: arrived, newest: complete(buf) == nil)
        }
    }

    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        print("stream ended: \(error?.localizedDescription ?? "closed by the server")")
        if headless || runFor > 0 || !reconnects { summary(); exit(0) }
        connected = false; buf = Data()   // the launcher is reconnecting to the phone: try again shortly
        DispatchQueue.main.async { self.onStatus?("connecting to the iPhone…") }
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { self.connect() }
    }

    func handle(_ type: UInt8, _ payload: Data, arrived: Double, newest: Bool) {
        switch type {
        case 0, 1, 2:
            let t = now()
            if lastArrival > 0 { gaps.append((t - lastArrival) * 1000) }
            lastArrival = t
            frames += 1; bytes += payload.count
            var units = nalUnits(payload)
            if type != 1 {
                keys += 1
                var changed = false
                for u in units where parameterSetTypes.contains(nalType(u)) && ps[nalType(u)] != u { ps[nalType(u)] = u; changed = true }
                if changed || format == nil, let fd = makeFormat(ps) { format = fd }
                if type == 2 { session = nil }
            }
            units.removeAll { parameterSetTypes.contains(nalType($0)) }
            var au = Data()
            for u in units { var n = UInt32(u.count).bigEndian; au.append(Data(bytes: &n, count: 4)); au.append(u) }
            decode(au, arrived: arrived, display: newest || syncDecode)
        case 3:
            if let json = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] {
                if let d = json["description"] as? String, let hvcC = Data(base64Encoded: d) {
                    ps = parameterSets(hvcC: hvcC); format = makeFormat(ps); session = nil
                }
                if let disp = json["display"] as? [String: Any], let w = disp["width"] as? Int, let h = disp["height"] as? Int {
                    displaySize = (w, h)
                }
            }
        case 4:
            print("rotation: \(String(data: payload, encoding: .utf8) ?? "?")")
        default:
            break
        }
    }

    func makeSession(_ fd: CMVideoFormatDescription) {
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ]
        var s: VTDecompressionSession?
        let st = VTDecompressionSessionCreate(allocator: nil, formatDescription: fd, decoderSpecification: nil,
                                              imageBufferAttributes: attrs as CFDictionary, outputCallback: nil,
                                              decompressionSessionOut: &s)
        if st != noErr { print("decoder error \(st)") }
        if let s {
            VTSessionSetProperty(s, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
            var hw: CFTypeRef?
            VTSessionCopyProperty(s, key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
                                  allocator: nil, valueOut: &hw)
            if !printedDecoder { printedDecoder = true; print("decoder session uses hardware: \((hw as? Bool).map { "\($0)" } ?? "unknown")") }
        }
        session = s
    }

    func decode(_ au: Data, arrived: Double, display: Bool) {
        guard let fd = format, !au.isEmpty else { return }
        if session == nil || !VTDecompressionSessionCanAcceptFormatDescription(session!, formatDescription: fd) { makeSession(fd) }
        guard let session else { return }
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: au.count, blockAllocator: nil,
                                           customBlockSource: nil, offsetToData: 0, dataLength: au.count,
                                           flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        guard let block else { return }
        au.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: au.count) }
        var sample: CMSampleBuffer?
        var size = au.count
        CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: fd, sampleCount: 1,
                                  sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1,
                                  sampleSizeArray: &size, sampleBufferOut: &sample)
        guard let sample else { return }
        let t0 = now()
        if syncDecode {
            var decodedAt = 0.0, image: CVImageBuffer?, failed = false
            let st = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, _, img, _, _ in
                decodedAt = now(); image = img; failed = status != noErr || img == nil
            }
            if st != noErr || failed || image == nil { errors += 1; return }
            decodes.append((decodedAt - t0) * 1000); lags.append((decodedAt - arrived) * 1000)
            show(image!)
            return
        }
        // Asynchronous: the decoder (mostly in VTDecoderXPCService) works on a burst back to back instead of one
        // round trip per frame. Frames that a newer one in the same burst will replace aren't output at all.
        decodeSeq += 1
        let seq = decodeSeq
        var flags: VTDecodeFrameFlags = [._EnableAsynchronousDecompression, ._1xRealTimePlayback]
        if !display { flags.insert(._DoNotOutputFrame) }
        let st = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: flags, infoFlagsOut: nil) { status, _, img, _, _ in
            let t = now()
            self.queue.addOperation {
                if status != noErr { self.errors += 1; return }
                self.decodes.append((t - t0) * 1000)
                if img != nil { self.lags.append((t - arrived) * 1000) }
            }
            if let img { self.show(img, seq: seq) }
        }
        if st != noErr { errors += 1 }
    }

    func show(_ pb: CVPixelBuffer, seq: Int = 0) {
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        if !printedSize {
            printedSize = true
            print("decoded frame size: \(w)x\(h)")
            if let snapshotPath, let cg = CIContext().createCGImage(CIImage(cvPixelBuffer: pb), from: CGRect(x: 0, y: 0, width: w, height: h)),
               let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: snapshotPath) as CFURL, "public.png" as CFString, 1, nil) {
                CGImageDestinationAddImage(dest, cg, nil)
                print("snapshot written: \(CGImageDestinationFinalize(dest))")
            }
        }
        if headless { return }
        let surface = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue()
        let crop: CGRect = displaySize.map { CGRect(x: 0, y: 0, width: min(1, Double($0.0) / Double(w)), height: min(1, Double($0.1) / Double(h))) }
            ?? CGRect(x: 0, y: 0, width: 1, height: 1)
        let aspect = CGFloat(Double(w) * crop.width / (Double(h) * crop.height))
        DispatchQueue.main.async {
            if seq != 0 { guard seq > self.shownSeq else { return }; self.shownSeq = seq }   // never step back to an older frame
            self.onAspect?(aspect)
            CATransaction.begin(); CATransaction.setDisableActions(true)
            self.layer.contents = surface
            self.layer.contentsRect = crop
            CATransaction.commit()
            self.shownBuffer = pb
        }
    }

    func report() {
        let t = now(), dt = t - tick
        let cpu = (cpuSeconds() - cpu0) / dt * 100
        let fps = Double(frames) / dt, mbps = Double(bytes) * 8 / dt / 1e6
        let stalls = gaps.filter { $0 > 100 }.count
        let line = String(format: "t=%3.0fs  %5.1f fps  gap p50 %3.0f p95 %3.0f max %4.0f ms  stalls>100ms %d  decode avg %4.1f max %4.1f ms  %4.1f Mbit/s  viewer CPU %3.0f%%  keyframes %d  errors %d",
                          t - started, fps, pct(gaps, 0.5), pct(gaps, 0.95), gaps.max() ?? 0, stalls,
                          decodes.isEmpty ? 0 : decodes.reduce(0, +) / Double(decodes.count), decodes.max() ?? 0, mbps, cpu, keys, errors)
        if let (sent, failed) = inputCounts?() { print(line + "  input sent \(sent) refused \(failed)") } else { print(line) }
        let status = !connected ? "connecting to the iPhone…" : frames == 0 ? "connected" : String(format: "%.0f fps", fps)
        DispatchQueue.main.async { self.onStatus?(status) }
        if frames >= 20 {  // a second with motion
            runLags += lags
            runGaps += gaps; runDecodes += decodes; runCPU.append(cpu); runFPS.append(fps); runMbps.append(mbps); runStalls += stalls
        }
        runErrors += errors
        frames = 0; bytes = 0; keys = 0; errors = 0; gaps = []; decodes = []; lags = []; tick = t; cpu0 = cpuSeconds()
        if runFor > 0, t - started >= runFor { summary(); exit(0) }
    }

    func summary() {
        guard !runFPS.isEmpty else { print("SUMMARY: no seconds with motion (move something on the phone)"); return }
        let avg = { (xs: [Double]) in xs.reduce(0, +) / Double(xs.count) }
        print(String(format: "SUMMARY over %d seconds with motion: %.1f fps avg, frame gap p50 %.0f / p95 %.0f / max %.0f ms, %d stalls >100 ms, decode avg %.1f ms (p95 %.1f), %.1f Mbit/s, viewer CPU %.0f%% avg, errors %d; arrival in viewer -> picture ready p50 %.1f / p95 %.1f / max %.1f ms (%@)",
                     runFPS.count, avg(runFPS), pct(runGaps, 0.5), pct(runGaps, 0.95), runGaps.max() ?? 0, runStalls,
                     avg(runDecodes), pct(runDecodes, 0.95), avg(runMbps), avg(runCPU), runErrors,
                     pct(runLags, 0.5), pct(runLags, 0.95), runLags.max() ?? 0, syncDecode ? "one frame at a time" : "asynchronous, newest only"))
    }
}

if headless {
    let viewer = Viewer(layer: CALayer())
    signal(SIGINT) { _ in exit(0) }
    signal(SIGTERM) { _ in exit(0) }
    viewer.start()
    RunLoop.main.run()
}

// --- Control: the window's input goes to the phone through the stream server --------------------------------------

/// Posts input to the server one request at a time, in order. While one is on its way, newer finger moves replace
/// older ones that haven't gone yet; presses and releases are never dropped.
final class Control {
    let base: String
    let http = URLSession(configuration: .ephemeral)
    var pending: [(path: String, body: [String: Any], move: Bool)] = []
    var busy = false
    var sent = 0, failed = 0   // counts only, for the per-second log: never what was typed or where
    let lock = NSLock()
    init(_ base: String) { self.base = base }

    /// Input sent and refused since the last call.
    func takeCounts() -> (Int, Int) {
        lock.lock(); defer { lock.unlock() }
        let c = (sent, failed); sent = 0; failed = 0
        return c
    }

    func send(_ path: String, _ body: [String: Any], move: Bool = false) {
        lock.lock()
        if move, let last = pending.last, last.move { pending.removeLast() }
        pending.append((path, body, move))
        let idle = !busy
        busy = true
        lock.unlock()
        if idle { next() }
    }

    private func next() {
        lock.lock()
        guard !pending.isEmpty else { busy = false; lock.unlock(); return }
        let item = pending.removeFirst()
        lock.unlock()
        var req = URLRequest(url: URL(string: base + item.path)!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: item.body)
        req.timeoutInterval = 5
        http.dataTask(with: req) { _, response, error in
            self.lock.lock()
            if error != nil || (response as? HTTPURLResponse)?.statusCode != 200 { self.failed += 1 } else { self.sent += 1 }
            self.lock.unlock()
            self.next()
        }.resume()
    }
}

/// macOS virtual key code -> USB HID keyboard usage (US layout keys; letters a-z are usages 4-29).
let hidUsage: [UInt16: Int] = {
    var m: [UInt16: Int] = [:]
    let letters: [(UInt16, Character)] = [(0x00, "a"), (0x0B, "b"), (0x08, "c"), (0x02, "d"), (0x0E, "e"), (0x03, "f"), (0x05, "g"),
        (0x04, "h"), (0x22, "i"), (0x26, "j"), (0x28, "k"), (0x25, "l"), (0x2E, "m"), (0x2D, "n"), (0x1F, "o"), (0x23, "p"),
        (0x0C, "q"), (0x0F, "r"), (0x01, "s"), (0x11, "t"), (0x20, "u"), (0x09, "v"), (0x0D, "w"), (0x07, "x"), (0x10, "y"), (0x06, "z")]
    for (code, ch) in letters { m[code] = 4 + Int(ch.asciiValue! - Character("a").asciiValue!) }
    let digits: [UInt16] = [0x12, 0x13, 0x14, 0x15, 0x17, 0x16, 0x1A, 0x1C, 0x19, 0x1D]   // 1 ... 9, 0
    for (i, code) in digits.enumerated() { m[code] = 30 + i }
    let rest: [UInt16: Int] = [0x24: 40, 0x4C: 40, 0x35: 41, 0x33: 42, 0x30: 43, 0x31: 44, 0x1B: 45, 0x18: 46, 0x21: 47,
        0x1E: 48, 0x2A: 49, 0x29: 51, 0x27: 52, 0x32: 53, 0x2B: 54, 0x2F: 55, 0x2C: 56, 0x75: 76,
        0x7C: 79, 0x7B: 80, 0x7D: 81, 0x7E: 82]   // return, enter, esc, delete, tab, space, - = [ ] \ ; ' ` , . / fwd-delete, arrows
    m.merge(rest) { a, _ in a }
    return m
}()

final class PhoneView: NSView {
    var control: Control?
    var aspect: CGFloat = 752.0 / 1344.0
    var touching = false
    var scrollAt: CGPoint?
    var held = Set<Int>()

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Where the picture is drawn inside the view (aspect fit).
    var pictureRect: CGRect {
        let b = bounds
        guard b.width > 0, b.height > 0 else { return b }
        if b.width / b.height > aspect {
            let w = b.height * aspect
            return CGRect(x: (b.width - w) / 2, y: 0, width: w, height: b.height)
        }
        let h = b.width / aspect
        return CGRect(x: 0, y: (b.height - h) / 2, width: b.width, height: h)
    }

    /// The event's point as a fraction of the phone screen, from the top left; nil outside the picture unless clamped.
    func point(_ e: NSEvent, clamp: Bool) -> CGPoint? {
        let r = pictureRect, p = convert(e.locationInWindow, from: nil)
        let x = (p.x - r.minX) / r.width, y = 1 - (p.y - r.minY) / r.height
        if !clamp && !(0 ... 1 ~= x && 0 ... 1 ~= y) { return nil }
        return CGPoint(x: min(max(x, 0), 1), y: min(max(y, 0), 1))
    }

    func touch(_ type: String, _ p: CGPoint, move: Bool = false) {
        control?.send("/touch", ["type": type, "x": Int((p.x * 65535).rounded()), "y": Int((p.y * 65535).rounded())], move: move)
    }

    override func mouseDown(with e: NSEvent) {
        guard control != nil, let p = point(e, clamp: false) else { return }
        touching = true
        touch("contact", p)
    }
    override func mouseDragged(with e: NSEvent) {
        guard touching, let p = point(e, clamp: true) else { return }
        touch("contact", p, move: true)
    }
    override func mouseUp(with e: NSEvent) {
        guard touching, let p = point(e, clamp: true) else { return }
        touching = false
        touch("release", p)
    }

    /// Scrolling becomes a finger drag, so lists scroll the way they scroll on the Mac. The scroll deltas give the
    /// content's movement, and on a touch screen the finger moves with the content. A two-finger trackpad scroll is
    /// one drag from fingers down to fingers up. A mouse wheel has no such phases: each burst of wheel clicks is one
    /// drag, lifted 0.15 s after the last click. A long scroll that reaches the edge of the screen lifts the finger
    /// and puts it down again in the middle, like flicking again.
    var wheelLift: DispatchWorkItem?
    override func scrollWheel(with e: NSEvent) {
        wheel(precise: e.hasPreciseScrollingDeltas, phase: e.phase, at: point(e, clamp: false),
              dx: e.scrollingDeltaX, dy: e.scrollingDeltaY)
    }

    func wheel(precise: Bool, phase: NSEvent.Phase, at start: CGPoint?, dx: CGFloat, dy: CGFloat) {
        guard control != nil else { return }
        let r = pictureRect
        func move(_ dx: CGFloat, _ dy: CGFloat) {
            guard var p = scrollAt else { return }
            p.x = min(max(p.x + dx / r.width, 0), 1)
            p.y = min(max(p.y + dy / r.height, 0), 1)
            if p.x <= 0.02 || p.x >= 0.98 || p.y <= 0.02 || p.y >= 0.98 {
                touch("release", p)
                p = CGPoint(x: 0.5, y: 0.5)
                touch("contact", p)
            } else {
                touch("contact", p, move: true)
            }
            scrollAt = p
        }
        if precise {
            if phase == .began, let start {
                scrollAt = start
                touch("contact", start)
            } else if phase == .changed {
                move(dx, dy)
            } else if phase == .ended || phase == .cancelled, let p = scrollAt {
                scrollAt = nil
                touch("release", p)
            }
            return
        }
        if scrollAt == nil {
            guard let start else { return }
            scrollAt = start
            touch("contact", start)
        }
        move(dx * 12, dy * 12)   // a wheel click is a "line": about 12 points
        wheelLift?.cancel()
        let lift = DispatchWorkItem { [weak self] in
            guard let self, let p = self.scrollAt else { return }
            self.scrollAt = nil
            self.touch("release", p)
        }
        wheelLift = lift
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: lift)
    }

    // Typing: the phone gets the full set of keys held down each time it changes (nothing is logged).
    func sendKeys() { control?.send("/key", ["usages": held.sorted()]) }
    override func keyDown(with e: NSEvent) {
        guard control != nil, let u = hidUsage[e.keyCode] else { return }
        if e.isARepeat { return }   // the phone repeats a held key by itself
        held.insert(u); sendKeys()
    }
    override func keyUp(with e: NSEvent) {
        guard control != nil, let u = hidUsage[e.keyCode] else { return }
        held.remove(u); sendKeys()
    }
    override func flagsChanged(with e: NSEvent) {
        guard control != nil else { return }
        let f = e.modifierFlags
        for (flag, usage) in [(NSEvent.ModifierFlags.control, 224), (.shift, 225), (.option, 226)] {
            if f.contains(flag) { held.insert(usage) } else { held.remove(usage) }
        }
        sendKeys()
    }

    /// Let go of everything, e.g. when the window stops being the active one.
    func releaseAll() {
        if touching || scrollAt != nil {
            touch("release", scrollAt ?? CGPoint(x: 0.5, y: 0.5))
            touching = false; scrollAt = nil
        }
        if !held.isEmpty { held.removeAll(); sendKeys() }
    }
}

final class Buttons: NSObject {
    let control: Control
    init(_ c: Control) { control = c }
    func press(_ name: String) { control.send("/button", ["name": name]) }
    @objc func home() { press("home") }
    @objc func appSwitcher() { press("home"); press("home") }
    @objc func lock() { press("lock") }
    @objc func volumeUp() { press("volume-up") }
    @objc func volumeDown() { press("volume-down") }
}

/// The MacBook's built-in screen, if there is one: windows go there rather than on an external monitor.
func builtInScreen() -> NSScreen? {
    NSScreen.screens.first {
        CGDisplayIsBuiltin(($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0) != 0
    } ?? NSScreen.main
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let appName = reconnects ? "iPhone over Wi-Fi" : "Mirrorcord Wi-Fi test"
let control = controlBase.map(Control.init)
let buttons = control.map(Buttons.init)

let mainMenu = NSMenu()
let appItem = NSMenuItem(); mainMenu.addItem(appItem)
let appMenu = NSMenu()
appMenu.addItem(withTitle: "Quit \(appName)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
appItem.submenu = appMenu
if let buttons {
    let phoneItem = NSMenuItem(); mainMenu.addItem(phoneItem)
    let phone = NSMenu(title: "Phone")
    for (title, sel, key, mods) in [("Home", #selector(Buttons.home), "h", NSEvent.ModifierFlags([.command, .shift])),
                                    ("App Switcher", #selector(Buttons.appSwitcher), "a", [.command, .shift]),
                                    ("Lock / Wake", #selector(Buttons.lock), "l", [.command]),
                                    ("Volume Up", #selector(Buttons.volumeUp), String(UnicodeScalar(NSUpArrowFunctionKey)!), [.command]),
                                    ("Volume Down", #selector(Buttons.volumeDown), String(UnicodeScalar(NSDownArrowFunctionKey)!), [.command])] {
        let item = phone.addItem(withTitle: title, action: sel, keyEquivalent: key)
        item.keyEquivalentModifierMask = mods
        item.target = buttons
    }
    phoneItem.submenu = phone
}
app.mainMenu = mainMenu

let screen = builtInScreen()
let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
let height = min(700, visible.height - 40), width = (height * 752 / 1344).rounded()
let window = NSWindow(contentRect: NSRect(x: visible.midX - width / 2, y: visible.midY - height / 2, width: width, height: height),
                      styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false, screen: screen)
window.title = appName
window.contentAspectRatio = NSSize(width: 752, height: 1344)
let view = PhoneView(frame: NSRect(x: 0, y: 0, width: width, height: height))
view.control = control
view.wantsLayer = true
view.layer?.backgroundColor = NSColor.black.cgColor
let content = CALayer()
content.contentsGravity = .resizeAspect
content.frame = view.bounds
content.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
view.layer?.addSublayer(content)
window.contentView = view
window.makeFirstResponder(view)
window.makeKeyAndOrderFront(nil)
app.activate(ignoringOtherApps: true)

final class WindowEvents: NSObject, NSWindowDelegate {
    let viewer: Viewer
    init(_ v: Viewer) { viewer = v }
    func windowWillClose(_ n: Notification) { viewer.queue.addOperation { self.viewer.summary(); exit(0) } }
    func windowDidResignKey(_ n: Notification) { view.releaseAll() }
}
let viewer = Viewer(layer: content)
viewer.onStatus = { window.title = "\(appName) — \($0)" }
if let control { viewer.inputCounts = control.takeCounts }
viewer.onAspect = { if abs(view.aspect - $0) > 0.001 { view.aspect = $0; window.contentAspectRatio = NSSize(width: $0 * 1000, height: 1000) } }
let events = WindowEvents(viewer)
window.delegate = events
signal(SIGINT) { _ in viewer.queue.addOperation { viewer.summary(); exit(0) } }
signal(SIGTERM) { _ in viewer.queue.addOperation { viewer.summary(); exit(0) } }
// WV_SELFTEST=1: feed the window a click, a drag, a two-finger scroll, a key and the Home button, then quit, to
// check what gets posted (point WV_CONTROL at a stand-in server, not at a phone).
if ProcessInfo.processInfo.environment["WV_SELFTEST"] != nil {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
        let r = view.pictureRect
        func at(_ fx: CGFloat, _ fy: CGFloat) -> NSPoint { view.convert(NSPoint(x: r.minX + fx * r.width, y: r.maxY - fy * r.height), to: nil) }
        func mouse(_ t: NSEvent.EventType, _ p: NSPoint) -> NSEvent {
            NSEvent.mouseEvent(with: t, location: p, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                               eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        print("SELFTEST picture rect \(r)")
        view.mouseDown(with: mouse(.leftMouseDown, at(0.5, 0.5))); view.mouseUp(with: mouse(.leftMouseUp, at(0.5, 0.5)))
        view.mouseDown(with: mouse(.leftMouseDown, at(0.1, 0.1)))
        view.mouseDragged(with: mouse(.leftMouseDragged, at(0.5, 0.9)))
        view.mouseUp(with: mouse(.leftMouseUp, at(0.9, 0.9)))
        view.mouseDown(with: mouse(.leftMouseDown, at(1.2, 0.5)))   // outside the picture: ignored
        let key = { (t: NSEvent.EventType) in NSEvent.keyEvent(with: t, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                              context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0x00)! }
        view.keyDown(with: key(.keyDown)); view.keyUp(with: key(.keyUp))
        buttons?.home()
        // trackpad: fingers down at the middle, content moves up 100 points (finger moves up), fingers up
        view.wheel(precise: true, phase: .began, at: CGPoint(x: 0.5, y: 0.5), dx: 0, dy: 0)
        view.wheel(precise: true, phase: .changed, at: nil, dx: 0, dy: -100)
        view.wheel(precise: true, phase: .ended, at: nil, dx: 0, dy: 0)
        // mouse wheel: three clicks down at the middle, then a long run that reaches the top edge
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            for _ in 0 ..< 3 { view.wheel(precise: false, phase: [], at: CGPoint(x: 0.5, y: 0.5), dx: 0, dy: -1) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            for _ in 0 ..< 30 { view.wheel(precise: false, phase: [], at: CGPoint(x: 0.5, y: 0.5), dx: 0, dy: -3) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { exit(0) }
    }
}
viewer.start()
app.run()
