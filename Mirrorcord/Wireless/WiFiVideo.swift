import CoreMedia
import Foundation
import QuartzCore
import VideoToolbox

/// The iPhone's screen over Wi-Fi: CoreDevice's display service streams it as H.264 in RTP to a UDP port inside the
/// tunnel, and VideoToolbox decodes it in hardware.
///
/// Mirrorcord asks for H.264 only: every Mac decodes it in hardware (HEVC isn't hardware-decoded on older Macs).
/// The phone wants a Receiver Report every second, or it stops sending after about 20 s. Protocol details follow
/// pymobiledevice3's display_service and screen_stream; the measurements behind them are in tools/wifi-test.
final class WiFiVideo {
    /// Every decoded frame, on a VideoToolbox thread: ready to show, with the time its last packet arrived.
    var onFrame: ((CMSampleBuffer, CVPixelBuffer, CFTimeInterval) -> Void)?
    /// Asked once per frame, on the tunnel thread, before it is decoded: false skips showing it (it is still decoded,
    /// since later frames build on it).
    var wantsFrame: (() -> Bool)?

    static let videoPayloadType: UInt8 = 123

    private let device: NativeDevice
    private let connection: RemoteXPCConnection
    private let port: UInt16
    private let phonePort: UInt16
    private let ourSSRC: UInt32
    private let phoneSSRC: UInt32
    private let lock = NSLock()
    private var stopped = false
    private var timer: DispatchSourceTimer?

    // Depacketizing (tunnel thread only).
    private var lastSeq: UInt16?
    private var highestSeq: UInt32 = 0
    private var packets: UInt64 = 0
    private var nals: [Data] = []
    private var fragment = Data()
    private var corrupt = false
    private var needKey = true
    private var lastKeyRequest: CFTimeInterval = 0
    private var parameterSets: (sps: Data, pps: Data)?
    private var format: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var visibleSize: CGSize?
    private let screenSize: CGSize?
    private var frameNumber = 0
    private var currentRTPTime: UInt32 = 0
    /// The phone's latest Sender Report: (its wall-clock time in Unix seconds, the RTP time then). 24 kHz RTP clock.
    private var senderReport: (unix: Double, rtp: UInt32)?
    private var windowAge: [Double] = []

    // Shared with the decoder threads.
    private var shownNumber = 0
    private var imageFormat: CMVideoFormatDescription?
    private(set) var lastFrameTime = CACurrentMediaTime()
    private(set) var startedAt = CACurrentMediaTime()

    // For the log, every 10 s.
    private var windowStart = CACurrentMediaTime()
    private var windowFrames = 0
    private var windowBytes = 0
    private var windowDropped = 0
    private var windowLag: [Double] = []

    /// Starts the stream. The phone shows that its screen is being shared until `stop()`.
    /// `screenSize`: the phone's screen in pixels (from lockdown), to crop the padding off the picture.
    init(device: NativeDevice, screenSize: CGSize?) throws {
        self.device = device
        self.screenSize = screenSize
        let tunnel = device.tunnel
        let relay = PacketRelay()
        let port = tunnel.openUDP { data, _ in relay.handler?(data) }
        let connection: RemoteXPCConnection
        do { connection = try device.open(VirtualKeyboard.displayServiceName) } catch { tunnel.closeUDP(port); throw error }
        let request = MediaStream.videoRequest(tunnel: tunnel, receiverPort: port, h264Only: true)
        func start() throws -> XPC {
            try CoreDevice.invoke(connection, feature: "com.apple.coredevice.feature.startmediastream",
                                  action: "com.apple.coredevice.action.mediastreamstart", input: request, timeout: 15)
        }
        let answer: XPC
        do {
            answer = try start()
        } catch {
            // A stream left running (by Mirrorcord's keyboard over USB, or a crash) blocks a new one: stop it, retry once.
            Log.info("Wi-Fi video: start failed (\(error.localizedDescription)); stopping old streams and retrying")
            VirtualKeyboard.stopStream(on: connection)
            do { answer = try start() } catch { tunnel.closeUDP(port); connection.close(); throw error }
        }
        UserDefaults.standard.set(true, forKey: VirtualKeyboard.streamFlag)
        self.port = port
        self.connection = connection
        // Names are from the phone's side: its "LocalSSRC" is the phone's, "RemoteSSRC" is ours.
        let config = answer["connection"]?["streamConfig"]
        phonePort = UInt16(truncatingIfNeeded: config?["SourcePort"]?.uint ?? 0)
        ourSSRC = UInt32(truncatingIfNeeded: config?["RemoteSSRC"]?.uint ?? 0)
        phoneSSRC = UInt32(truncatingIfNeeded: config?["LocalSSRC"]?.uint ?? 0)
        if phonePort == 0 || ourSSRC == 0 {
            Log.error("Wi-Fi video: the answer has no report address; the picture may stop after 20 s")
        }
        relay.handler = { [weak self] data in self?.packet(data) }

        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.sendReport() }
        timer.resume()
        self.timer = timer
    }

    /// Holds the packet handler until the stream is set up (packets that come before are dropped).
    private final class PacketRelay { var handler: ((Data) -> Void)? }

    deinit { stop() }

    /// Stops the stream on the phone (its "screen shared" indicator goes away). Blocks for up to 3 s.
    func stop() {
        lock.lock()
        let first = !stopped
        stopped = true
        lock.unlock()
        guard first else { return }
        timer?.cancel()
        device.tunnel.closeUDP(port)
        if !device.tunnel.isClosed { VirtualKeyboard.stopStream(on: connection) }
        connection.close()
        if let session { VTDecompressionSessionInvalidate(session) }
    }

    private var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

    // MARK: RTCP

    /// Receiver Report + an empty SDES, byte for byte what Xcode sends. Without it the phone stops after ~20 s.
    private func sendReport() {
        guard !isStopped, phonePort != 0, packets > 0 else { return }
        var b = Data([0x81, 0xC9, 0, 7])
        b.append(be32(ourSSRC)); b.append(be32(phoneSSRC))
        b.append(contentsOf: [0, 0, 0, 0])               // fraction lost, cumulative lost
        b.append(be32(highestSeq))
        b.append(contentsOf: [UInt8](repeating: 0, count: 12))   // jitter, last SR, delay since last SR
        b.append(contentsOf: [0x81, 0xCA, 0, 2]); b.append(be32(ourSSRC)); b.append(contentsOf: [1, 0, 0, 0])
        try? device.tunnel.sendUDP(from: port, to: phonePort, b)
    }

    /// Picture Loss Indication: asks the encoder for a keyframe after a packet went missing.
    private func requestKeyframe() {
        let now = CACurrentMediaTime()
        guard phonePort != 0, now - lastKeyRequest > 0.5 else { return }
        lastKeyRequest = now
        var b = Data([0x81, 0xCE, 0, 2])
        b.append(be32(ourSSRC)); b.append(be32(phoneSSRC))
        try? device.tunnel.sendUDP(from: port, to: phonePort, b)
    }

    private func be32(_ v: UInt32) -> Data { Data([UInt8(v >> 24), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)]) }

    // MARK: RTP → access units (RFC 6184: single NAL, STAP-A, FU-A)

    private func packet(_ data: Data) {
        guard data.count >= 12 else { return }
        let b = data.startIndex
        let pt = data[b + 1] & 0x7F
        if data[b + 1] == 200, data.count >= 20 {
            // The phone's Sender Report: which RTP time is which wall-clock time on the phone (for the lag in the log).
            let seconds = Double(UInt32(data[b + 8]) << 24 | UInt32(data[b + 9]) << 16 | UInt32(data[b + 10]) << 8 | UInt32(data[b + 11]))
            let fraction = Double(UInt32(data[b + 12]) << 24 | UInt32(data[b + 13]) << 16 | UInt32(data[b + 14]) << 8 | UInt32(data[b + 15]))
            let rtp = UInt32(data[b + 16]) << 24 | UInt32(data[b + 17]) << 16 | UInt32(data[b + 18]) << 8 | UInt32(data[b + 19])
            lock.lock(); senderReport = (seconds - 2_208_988_800 + fraction / 4_294_967_296, rtp); lock.unlock()
            return
        }
        guard pt == Self.videoPayloadType else { return }   // other RTCP, and the phone's side stream
        currentRTPTime = UInt32(data[b + 4]) << 24 | UInt32(data[b + 5]) << 16 | UInt32(data[b + 6]) << 8 | UInt32(data[b + 7])
        packets += 1
        windowBytes += data.count
        let seq = UInt16(data[b + 2]) << 8 | UInt16(data[b + 3])
        let cycles = highestSeq & 0xFFFF_0000
        var extended = cycles | UInt32(seq)
        if highestSeq != 0, seq < UInt16(highestSeq & 0xFFFF), UInt16(highestSeq & 0xFFFF) - seq > 0x8000 { extended &+= 0x1_0000 }
        if highestSeq == 0 || Int32(bitPattern: extended &- highestSeq) > 0 { highestSeq = extended }
        if let lastSeq, seq != lastSeq &+ 1 { corrupt = true; fragment.removeAll() }
        lastSeq = seq

        var header = 12 + Int(data[b] & 0x0F) * 4
        if data[b] & 0x10 != 0, data.count >= header + 4 {
            header += 4 + (Int(data[b + header + 2]) << 8 | Int(data[b + header + 3])) * 4
        }
        if data.count > header {
            let payload = data.subdata(in: b + header ..< data.endIndex)
            let p = payload.startIndex
            let kind = payload[p] & 0x1F
            switch kind {
            case 1...23:
                nals.append(payload)
            case 24:   // STAP-A
                var i = p + 1
                while i + 2 <= payload.endIndex {
                    let n = Int(payload[i]) << 8 | Int(payload[i + 1])
                    guard i + 2 + n <= payload.endIndex else { break }
                    nals.append(payload.subdata(in: i + 2 ..< i + 2 + n))
                    i += 2 + n
                }
            case 28:   // FU-A
                guard payload.count > 2 else { break }
                let fu = payload[p + 1]
                if fu & 0x80 != 0 {
                    fragment = Data([(payload[p] & 0xE0) | (fu & 0x1F)])
                    fragment.append(payload.subdata(in: p + 2 ..< payload.endIndex))
                } else if !fragment.isEmpty {
                    fragment.append(payload.subdata(in: p + 2 ..< payload.endIndex))
                }
                if fu & 0x40 != 0, !fragment.isEmpty {
                    nals.append(fragment)
                    fragment = Data()
                }
            default:
                break
            }
        }
        if data[b + 1] & 0x80 != 0 { accessUnitEnded(arrived: CACurrentMediaTime()) }
    }

    private func accessUnitEnded(arrived: CFTimeInterval) {
        var units = nals
        nals.removeAll(keepingCapacity: true)
        lock.lock(); let decoderAsked = pendingKeyRequest; pendingKeyRequest = false; lock.unlock()
        if decoderAsked { needKey = true; requestKeyframe() }
        if corrupt {
            corrupt = false
            needKey = true
            windowDropped += 1
            requestKeyframe()
            return
        }
        guard !units.isEmpty else { return }
        // Each keyframe starts with a NAL of type 18 holding a QuickTime 'avc1' sample description: its avcC record
        // has the SPS and PPS, and its width and height are the visible picture (the coded one is padded to 16s).
        if let i = units.firstIndex(where: { $0[$0.startIndex] & 0x1F == 18 }) {
            if let found = Self.parameterSets(fromDescription: units[i]) {
                if parameterSets == nil || parameterSets! != found.sets {
                    if parameterSets == nil {
                        Log.info("Wi-Fi video: sample description says \(found.visible.map { "\(Int($0.width))x\(Int($0.height))" } ?? "no size")")
                    }
                    parameterSets = found.sets
                    visibleSize = Self.visiblePart(of: found.visible, screen: screenSize)
                    format = Self.makeFormat(found.sets, visible: visibleSize)
                    if let session { VTDecompressionSessionInvalidate(session) }
                    session = nil
                }
            }
            units.remove(at: i)
        }
        units.removeAll { let t = $0[$0.startIndex] & 0x1F; return t == 7 || t == 8 }
        let key = units.contains { $0[$0.startIndex] & 0x1F == 5 }
        if needKey {
            guard key else { requestKeyframe(); return }
            needKey = false
        }
        guard let format, !units.isEmpty else { return }
        var au = Data(capacity: units.reduce(0) { $0 + $1.count + 4 })
        for u in units {
            var n = UInt32(u.count).bigEndian
            au.append(Data(bytes: &n, count: 4))
            au.append(u)
        }
        decode(au, format: format, arrived: arrived, rtp: currentRTPTime, show: wantsFrame?() ?? true)
        logWindow(arrived)
    }

    private func logWindow(_ now: CFTimeInterval) {
        windowFrames += 1
        let elapsed = now - windowStart
        guard elapsed >= 10 else { return }
        lock.lock()
        let lags = windowLag.sorted(), ages = windowAge.sorted()
        windowLag.removeAll(keepingCapacity: true); windowAge.removeAll(keepingCapacity: true)
        lock.unlock()
        let median = lags.isEmpty ? "n/a" : String(format: "%.0f ms", lags[lags.count / 2])
        let age = ages.isEmpty ? "n/a" : String(format: "%.0f ms median, %.0f ms p95", ages[ages.count / 2], ages[min(ages.count - 1, ages.count * 95 / 100)])
        Log.info(String(format: "Wi-Fi video: %.1f fps, %.1f Mbit/s, decoded in %@ (median), phone to Mac %@, %d frames dropped",
                        Double(windowFrames) / elapsed, Double(windowBytes) * 8 / elapsed / 1_000_000, median, age, windowDropped))
        windowStart = now; windowFrames = 0; windowBytes = 0; windowDropped = 0
    }

    /// SPS and PPS from the avcC record in the type-18 NAL, and the width and height of its sample description.
    static func parameterSets(fromDescription nal: Data) -> (sets: (sps: Data, pps: Data), visible: CGSize?)? {
        let bytes = [UInt8](nal)
        func find(_ tag: String) -> Int? {
            let t = [UInt8](tag.utf8)
            guard bytes.count >= t.count else { return nil }
            for i in 0 ... bytes.count - t.count where bytes[i] == t[0] && Array(bytes[i ..< i + t.count]) == t { return i }
            return nil
        }
        guard let avcC = find("avcC") else { return nil }
        var i = avcC + 4 + 5
        func list(_ countMask: UInt8) -> [Data] {
            guard i < bytes.count else { return [] }
            let count = Int(bytes[i] & countMask); i += 1
            var out: [Data] = []
            for _ in 0 ..< count {
                guard i + 2 <= bytes.count else { break }
                let n = Int(bytes[i]) << 8 | Int(bytes[i + 1]); i += 2
                guard i + n <= bytes.count else { break }
                out.append(Data(bytes[i ..< i + n])); i += n
            }
            return out
        }
        let spsList = list(0x1F), ppsList = list(0xFF)
        guard let sps = spsList.first, let pps = ppsList.first else { return nil }
        var visible: CGSize?
        if let avc1 = find("avc1"), avc1 + 32 <= bytes.count {
            let w = Int(bytes[avc1 + 28]) << 8 | Int(bytes[avc1 + 29])
            let h = Int(bytes[avc1 + 30]) << 8 | Int(bytes[avc1 + 31])
            if w > 0, h > 0 { visible = CGSize(width: w, height: h) }
        }
        return ((sps, pps), visible)
    }

    /// The picture's visible part: the phone's screen, turned like the picture, when the picture is that padded to
    /// multiples of 16 (752x1344 for a 750x1334 screen). Otherwise the whole picture.
    static func visiblePart(of coded: CGSize?, screen: CGSize?) -> CGSize? {
        guard let coded, let screen, screen.width > 0, screen.height > 0 else { return coded }
        let turned = (coded.width > coded.height) != (screen.width > screen.height)
            ? CGSize(width: screen.height, height: screen.width) : screen
        let dw = coded.width - turned.width, dh = coded.height - turned.height
        return dw >= 0 && dw < 16 && dh >= 0 && dh < 16 ? turned : coded
    }

    /// The format of the coded stream. When the visible picture is smaller than the coded one (padded to 16s), the
    /// format carries a clean aperture for it: the decoder crops to it (see `makeSession`).
    static func makeFormat(_ sets: (sps: Data, pps: Data), visible: CGSize?) -> CMVideoFormatDescription? {
        let sps = [UInt8](sets.sps), pps = [UInt8](sets.pps)
        var format: CMVideoFormatDescription?
        let status = sps.withUnsafeBufferPointer { a in
            pps.withUnsafeBufferPointer { b -> OSStatus in
                CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: nil, parameterSetCount: 2, parameterSetPointers: [a.baseAddress!, b.baseAddress!],
                    parameterSetSizes: [a.count, b.count], nalUnitHeaderLength: 4, formatDescriptionOut: &format)
            }
        }
        if status != noErr { Log.error("Wi-Fi video: bad parameter sets (\(status))") }
        guard let base = format, let visible else { return format }
        let coded = CMVideoFormatDescriptionGetDimensions(base)
        let w = Int32(visible.width), h = Int32(visible.height)
        guard w > 0, h > 0, w <= coded.width, h <= coded.height, w != coded.width || h != coded.height else { return base }
        // The visible part is the top-left corner: the aperture's centre sits half the padding left of and above
        // the coded picture's centre.
        var extensions = (CMFormatDescriptionGetExtensions(base) as? [CFString: Any]) ?? [:]
        extensions[kCMFormatDescriptionExtension_CleanAperture] = [
            kCMFormatDescriptionKey_CleanApertureWidth: Int(w),
            kCMFormatDescriptionKey_CleanApertureHeight: Int(h),
            kCMFormatDescriptionKey_CleanApertureHorizontalOffset: Double(w - coded.width) / 2,
            kCMFormatDescriptionKey_CleanApertureVerticalOffset: Double(h - coded.height) / 2,
        ] as [CFString: Any]
        var cropped: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreate(allocator: nil, codecType: kCMVideoCodecType_H264, width: coded.width, height: coded.height,
                                       extensions: extensions as CFDictionary, formatDescriptionOut: &cropped)
        return cropped ?? base
    }

    // MARK: Decoding

    private func makeSession(_ format: CMVideoFormatDescription) -> VTDecompressionSession? {
        let coded = CMVideoFormatDescriptionGetDimensions(format)
        var attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ]
        // The coded picture is padded to multiples of 16 (752x1344 for a 750x1334 screen): crop to the visible part.
        var crop: CGRect?
        if let aperture = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_CleanAperture) as? [CFString: Any],
           let w = (aperture[kCMFormatDescriptionKey_CleanApertureWidth] as? NSNumber)?.intValue,
           let h = (aperture[kCMFormatDescriptionKey_CleanApertureHeight] as? NSNumber)?.intValue {
            crop = CGRect(x: 0, y: 0, width: w, height: h)
            attributes[kCVPixelBufferWidthKey as String] = w
            attributes[kCVPixelBufferHeightKey as String] = h
        }
        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(allocator: nil, formatDescription: format, decoderSpecification: nil,
                                                  imageBufferAttributes: attributes as CFDictionary, outputCallback: nil,
                                                  decompressionSessionOut: &session)
        guard status == noErr, let session else { Log.error("Wi-Fi video: no decoder (\(status))"); return nil }
        VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        if crop != nil {
            let transfer: [CFString: Any] = [kVTPixelTransferPropertyKey_ScalingMode: kVTScalingMode_CropSourceToCleanAperture]
            VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_PixelTransferProperties, value: transfer as CFDictionary)
        }
        var hardware: CFTypeRef?
        VTSessionCopyProperty(session, key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
                              allocator: nil, valueOut: &hardware)
        Log.info("Wi-Fi video: \(coded.width)x\(coded.height) H.264\(crop.map { ", shown as \(Int($0.width))x\(Int($0.height))" } ?? ""), hardware decoding \((hardware as? Bool).map { $0 ? "on" : "off" } ?? "unknown")")
        return session
    }

    private func decode(_ au: Data, format: CMVideoFormatDescription, arrived: CFTimeInterval, rtp: UInt32, show: Bool) {
        if session == nil { session = makeSession(format) }
        guard let session else { return }
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: au.count, blockAllocator: nil,
                                           customBlockSource: nil, offsetToData: 0, dataLength: au.count,
                                           flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        guard let block else { return }
        au.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: au.count) }
        var sample: CMSampleBuffer?
        var size = au.count
        CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
                                  sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1,
                                  sampleSizeArray: &size, sampleBufferOut: &sample)
        guard let sample else { return }
        frameNumber += 1
        let number = frameNumber
        // Asynchronous: the decoder works through a burst back to back instead of one round trip per frame.
        var flags: VTDecodeFrameFlags = [._EnableAsynchronousDecompression, ._1xRealTimePlayback]
        if !show { flags.insert(._DoNotOutputFrame) }
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: flags, infoFlagsOut: nil) {
            [weak self] status, _, image, _, _ in
            guard let self else { return }
            guard status == noErr, let image else {
                if status != noErr { self.decodeFailed(status) }
                return
            }
            self.decoded(image, number: number, arrived: arrived, rtp: rtp)
        }
        if status != noErr { decodeFailed(status) }
    }

    private func decodeFailed(_ status: OSStatus) {
        Log.error("Wi-Fi video: decode failed (\(status)); asking for a keyframe")
        // On the tunnel thread at the next packet: needKey is the depacketizer's.
        lock.lock(); pendingKeyRequest = true; lock.unlock()
    }
    private var pendingKeyRequest = false

    private func decoded(_ image: CVPixelBuffer, number: Int, arrived: CFTimeInterval, rtp: UInt32) {
        let now = CACurrentMediaTime()
        let wall = Date().timeIntervalSince1970
        lock.lock()
        if let report = senderReport {
            // Phone capture -> ready to show here, from the two clocks (both set by network time; ±tens of ms).
            let captured = report.unix + Double(Int32(bitPattern: rtp &- report.rtp)) / 24000
            let age = (wall - captured) * 1000
            if age > -500, age < 5000 { windowAge.append(age) }
        }
        guard number > shownNumber else { lock.unlock(); return }   // never step back to an older frame
        shownNumber = number
        lastFrameTime = now
        windowLag.append((now - arrived) * 1000)
        var format = imageFormat
        if format == nil || !CMVideoFormatDescriptionMatchesImageBuffer(format!, imageBuffer: image) {
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: image, formatDescriptionOut: &format)
            imageFormat = format
        }
        lock.unlock()
        guard let format else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: image, formatDescription: format,
                                                 sampleTiming: &timing, sampleBufferOut: &sample)
        if let sample { onFrame?(sample, image, arrived) }
    }
}
