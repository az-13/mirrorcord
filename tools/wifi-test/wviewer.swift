// Mirrorcord Wi-Fi test: a native viewer for pymobiledevice3's screen-stream server. It decodes the HEVC
// stream with VideoToolbox, the way Mirrorcord would, shows it, and prints smoothness and load once a second.
// Usage: wviewer [base URL, default http://127.0.0.1:8080] [seconds, default 0 = until closed]
import AppKit
import CoreMedia
import QuartzCore
import VideoToolbox

let args = CommandLine.arguments
let base = args.count > 1 ? args[1] : "http://127.0.0.1:8080"
let runFor = args.count > 2 ? Double(args[2]) ?? 0 : 0
let headless = args.count > 3 && args[3] == "headless"   // decode and measure only: no window, no Dock icon
let h264 = ProcessInfo.processInfo.environment["WV_CODEC"] == "h264"   // the H.264 relay of wifi_stream.py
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

    // Stats for the current second, and for the whole run (only seconds with motion count there).
    var frames = 0, bytes = 0, keys = 0, errors = 0
    var gaps: [Double] = [], decodes: [Double] = []
    var lastArrival = 0.0
    var tick = now(), cpu0 = cpuSeconds(), started = now()
    var runGaps: [Double] = [], runDecodes: [Double] = [], runCPU: [Double] = [], runFPS: [Double] = [], runMbps: [Double] = []
    var runStalls = 0, runErrors = 0

    init(layer: CALayer) { self.layer = layer }

    func start() {
        print("hardware decode on this Mac: HEVC \(VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)),"
              + " H.264 \(VTIsHardwareDecodeSupported(kCMVideoCodecType_H264)); decoding \(h264 ? "H.264" : "HEVC")")
        let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: queue)
        session.dataTask(with: URL(string: base + "/stream.bin")!).resume()
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in self.queue.addOperation { self.report() } }
    }

    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        buf.append(data)
        while buf.count >= 5 {
            let s = buf.startIndex
            let len = Int(buf[s]) << 24 | Int(buf[s + 1]) << 16 | Int(buf[s + 2]) << 8 | Int(buf[s + 3])
            guard buf.count >= 4 + len else { break }
            let type = buf[s + 4]
            let payload = buf.subdata(in: s + 5 ..< s + 4 + len)
            buf = buf.subdata(in: s + 4 + len ..< buf.endIndex)
            handle(type, payload)
        }
    }

    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        print("stream ended: \(error?.localizedDescription ?? "closed by the server")")
        summary()
        exit(0)
    }

    func handle(_ type: UInt8, _ payload: Data) {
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
            decode(au)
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

    func decode(_ au: Data) {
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
        var decodedAt = 0.0, image: CVImageBuffer?, failed = false
        let st = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, _, img, _, _ in
            decodedAt = now(); image = img; failed = status != noErr || img == nil
        }
        if st != noErr || failed || image == nil { errors += 1; return }
        decodes.append((decodedAt - t0) * 1000)
        let pb = image!
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        if !printedSize { printedSize = true; print("decoded frame size: \(w)x\(h)") }
        if headless { return }
        let surface = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue()
        let crop: CGRect = displaySize.map { CGRect(x: 0, y: 0, width: min(1, Double($0.0) / Double(w)), height: min(1, Double($0.1) / Double(h))) }
            ?? CGRect(x: 0, y: 0, width: 1, height: 1)
        DispatchQueue.main.async {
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
        print(line)
        if frames >= 20 {  // a second with motion
            runGaps += gaps; runDecodes += decodes; runCPU.append(cpu); runFPS.append(fps); runMbps.append(mbps); runStalls += stalls
        }
        runErrors += errors
        frames = 0; bytes = 0; keys = 0; errors = 0; gaps = []; decodes = []; tick = t; cpu0 = cpuSeconds()
        if runFor > 0, t - started >= runFor { summary(); exit(0) }
    }

    func summary() {
        guard !runFPS.isEmpty else { print("SUMMARY: no seconds with motion (move something on the phone)"); return }
        let avg = { (xs: [Double]) in xs.reduce(0, +) / Double(xs.count) }
        print(String(format: "SUMMARY over %d seconds with motion: %.1f fps avg, frame gap p50 %.0f / p95 %.0f / max %.0f ms, %d stalls >100 ms, decode avg %.1f ms (p95 %.1f), %.1f Mbit/s, viewer CPU %.0f%% avg, errors %d",
                     runFPS.count, avg(runFPS), pct(runGaps, 0.5), pct(runGaps, 0.95), runGaps.max() ?? 0, runStalls,
                     avg(runDecodes), pct(runDecodes, 0.95), avg(runMbps), avg(runCPU), runErrors))
    }
}

if headless {
    let viewer = Viewer(layer: CALayer())
    signal(SIGINT) { _ in exit(0) }
    signal(SIGTERM) { _ in exit(0) }
    viewer.start()
    RunLoop.main.run()
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 375, height: 667), styleMask: [.titled, .closable, .miniaturizable, .resizable],
                      backing: .buffered, defer: false)
window.title = "Mirrorcord Wi-Fi test"
let view = NSView(frame: window.contentLayoutRect)
view.wantsLayer = true
view.layer?.backgroundColor = NSColor.black.cgColor
let content = CALayer()
content.contentsGravity = .resizeAspect
content.frame = view.bounds
content.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
view.layer?.addSublayer(content)
window.contentView = view
window.center()
window.makeKeyAndOrderFront(nil)

final class Quit: NSObject, NSWindowDelegate {
    let viewer: Viewer
    init(_ v: Viewer) { viewer = v }
    func windowWillClose(_ n: Notification) { viewer.queue.addOperation { self.viewer.summary(); exit(0) } }
}
let viewer = Viewer(layer: content)
let quit = Quit(viewer)
window.delegate = quit
signal(SIGINT) { _ in viewer.queue.addOperation { viewer.summary(); exit(0) } }
viewer.start()
app.run()
