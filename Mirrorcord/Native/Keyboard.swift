import Compression
import Foundation

/// A virtual USB keyboard on the iPhone, through dtuhidd's universalhidservice (the way macOS Universal Control puts a
/// Mac keyboard on an iPad).
///
/// iOS only accepts its keys while a screen stream to this Mac is running: without one, backboardd treats the keyboard
/// as an unauthenticated accessory and drops every key. So opening the keyboard starts a video stream whose packets
/// are simply dropped (the tunnel ignores everything but TCP), and closing it stops the stream. While it runs the
/// iPhone shows that its screen is being shared, and it blocks its own camera and microphone, so NativeControl closes
/// the keyboard soon after the last key. Protocol details follow pymobiledevice3's hid_service and display_service.
final class VirtualKeyboard {
    static let serviceName = "com.apple.coredevice.hid.universalhidservice"
    static let displayServiceName = "com.apple.coredevice.displayservice"
    static let feature = "com.apple.coredevice.feature.remote.universalhidservice"
    /// Session-specific ids have bit 32 set, like Universal Control's.
    static let requestedServiceID: UInt64 = 0x1_0000_2001
    /// Set while a stream of ours may be running, so one left behind by a crash is stopped on the next connection.
    static let streamFlag = "nativeKeyboardStreamOpen"

    private let display: RemoteXPCConnection   // the stream lives as long as this connection
    private let hid: RemoteXPCConnection
    let serviceID: UInt64
    /// False over Wi-Fi: the picture's stream is already running, and stopping streams would stop the picture.
    private let ownsStream: Bool
    private var closed = false
    private let lock = NSLock()

    /// Seconds per step of the last open, for the log.
    private(set) var timings: [(String, Double)] = []

    /// The two service connections a keyboard needs. Opening them takes a few tenths of a second, so NativeControl
    /// opens a pair ahead of time and the first key only waits for the stream to start.
    struct Connections {
        let display: RemoteXPCConnection
        let hid: RemoteXPCConnection

        /// One after the other: opened side by side they were slower.
        static func open(_ device: NativeDevice) throws -> Connections {
            let display = try device.open(VirtualKeyboard.displayServiceName)
            do { return Connections(display: display, hid: try device.open(VirtualKeyboard.serviceName)) }
            catch { display.close(); throw error }
        }
        var isOpen: Bool { display.isOpen && hid.isOpen }
        func close() { hid.close(); display.close() }
    }

    /// `connections`: a pair opened earlier, used if still open (otherwise new ones are opened).
    /// `startsStream`: false when a screen stream to this Mac is already running (the Wi-Fi picture).
    init(device: NativeDevice, connections spare: Connections? = nil, startsStream: Bool = true) throws {
        ownsStream = startsStream
        var t = Date(), steps: [(String, Double)] = []
        func mark(_ step: String) { steps.append((step, Date().timeIntervalSince(t))); t = Date() }
        // Both connections before the stream: opening one while the stream pours video into the tunnel is slower.
        if let spare, spare.isOpen {
            display = spare.display
            hid = spare.hid
            mark("ready connections")
        } else {
            spare?.close()
            let fresh = try Connections.open(device)
            display = fresh.display
            hid = fresh.hid
            mark("connect")
        }
        do {
            if startsStream {
                UserDefaults.standard.set(true, forKey: Self.streamFlag)
                _ = try CoreDevice.invoke(display, feature: "com.apple.coredevice.feature.startmediastream",
                                          action: "com.apple.coredevice.action.mediastreamstart",
                                          input: MediaStream.videoRequest(tunnel: device.tunnel), timeout: 15)
                mark("stream start")
            }
            // backboardd re-checks the HID surfaces against the stream asynchronously; nothing reports when.
            // pymobiledevice3 waits 0.5 s here; on an iPhone SE (iOS 27) keys landed with no wait at all.
            Thread.sleep(forTimeInterval: Self.settle("keyboardStreamSettle", 0.05))
            let reply = try hid.request(Self.createServiceRequest(), timeout: 10)
            serviceID = reply["serviceID"]?.uint ?? Self.requestedServiceID
            mark("create keyboard")
        } catch {
            hid.close()
            if startsStream { Self.stopStream(on: display) }
            display.close()
            throw error
        }
        // A Shift pressed while the new keyboard is still attaching stays latched: give it a moment.
        // (pymobiledevice3: 0.3 s; keys landed with none on the test phone.)
        Thread.sleep(forTimeInterval: Self.settle("keyboardCreateSettle", 0.05))
        timings = steps
    }

    var isOpen: Bool { lock.lock(); defer { lock.unlock() }; return !closed && hid.isOpen && display.isOpen }

    /// Every report carries the full set of keys held down; an empty set releases them all.
    /// A pause the iPhone needs between setup steps; a default can override it while measuring.
    static func settle(_ key: String, _ standard: Double) -> Double {
        UserDefaults.standard.object(forKey: key) == nil ? standard : max(0, min(UserDefaults.standard.double(forKey: key), 2))
    }

    func send(_ usages: [UInt8]) throws {
        try hid.send(.dict([
            ("featureIdentifier", .string(Self.feature)),
            ("messageType", .string("Request")),
            ("payload", .dict([("send", .dict([("_0", .data(Self.report(usages))), ("_1", .uint64(serviceID))]))])),
        ]))
    }

    /// One key press: down, a short hold, up.
    func press(_ usages: [UInt8]) throws {
        try send(usages)
        Thread.sleep(forTimeInterval: 0.03)
        try send([])
        Thread.sleep(forTimeInterval: 0.015)
    }

    /// Shift is down on the iPhone, between the capitals of a run.
    private var holdsShift = false

    /// One key press with Shift, which stays down for the next one, until `releaseShift()`. It goes down in a report of
    /// its own first: a simultaneous Shift+key chord comes out lower-case. And it isn't tapped again for every letter of
    /// a run: iOS takes that for Caps Lock.
    func pressShifted(_ usage: UInt8) throws {
        if !holdsShift {
            try send([Self.leftShift])
            Thread.sleep(forTimeInterval: 0.02)
            holdsShift = true
        }
        try send([Self.leftShift, usage])
        Thread.sleep(forTimeInterval: 0.03)
        try send([Self.leftShift])
        Thread.sleep(forTimeInterval: 0.012)
    }

    func releaseShift() throws {
        guard holdsShift else { return }
        holdsShift = false
        try send([])
    }

    func close() {
        lock.lock()
        let first = !closed
        closed = true
        lock.unlock()
        guard first else { return }
        try? send([])
        Thread.sleep(forTimeInterval: 0.1)   // dtuhidd handles messages asynchronously
        hid.close()
        if ownsStream { Self.stopStream(on: display) }
        display.close()
    }

    /// Stops every media stream (the stream request has no handle of its own to stop just ours).
    @discardableResult
    static func stopStream(on connection: RemoteXPCConnection) -> Bool {
        do {
            _ = try CoreDevice.invoke(connection, feature: "com.apple.coredevice.feature.stopmediastream",
                                      action: "com.apple.coredevice.action.mediastreamstop",
                                      input: .dict([("stopAll", .bool(true))]), timeout: 3)
            UserDefaults.standard.removeObject(forKey: streamFlag)
            return true
        } catch {
            Log.error("keyboard: couldn't stop the screen stream: \(error)")
            return false
        }
    }

    /// After a crash or a forced quit: stop the stream a previous run left running.
    static func stopLeftoverStream(_ device: NativeDevice) {
        guard UserDefaults.standard.bool(forKey: streamFlag) else { return }
        Log.info("keyboard: stopping a screen stream left by an earlier run")
        guard let connection = try? device.open(displayServiceName) else { return }
        stopStream(on: connection)
        connection.close()
    }

    // MARK: Wire formats

    /// 39 bytes: report id 1, a 240-bit bitmap of pressed usages (page 7), a 48-bit host timestamp, 2 reserved bytes.
    static func report(_ usages: [UInt8], timestamp: UInt64 = DispatchTime.now().uptimeNanoseconds) -> Data {
        var bytes = [UInt8](repeating: 0, count: 39)
        bytes[0] = 0x01
        for usage in usages where usage < 240 { bytes[1 + Int(usage) / 8] |= 1 << (usage % 8) }
        for i in 0..<6 { bytes[31 + i] = UInt8(truncatingIfNeeded: timestamp >> (8 * UInt64(i))) }
        return Data(bytes)
    }

    /// createService, shaped like a Universal Control keyboard. Values inside `_CoreDevice_codablePropertyStorage` are
    /// wrapped in Swift-Codable type envelopes, or dtuhidd rejects them.
    static func createServiceRequest() -> XPC {
        let product = "Mirrorcord keyboard"
        let pair: XPC = .dict([("DeviceUsage", .int64(6)), ("DeviceUsagePage", .int64(1))])
        let storage: XPC = .dict([
            ("Manufacturer", .dict([("string", .string("Mirrorcord"))])),
            ("Product", .dict([("string", .string(product))])),
            ("ProductID", .dict([("int", .int64(0x0250))])),
            ("VendorID", .dict([("int", .int64(0x05AC))])),
            ("PrimaryUsage", .dict([("int", .int64(6))])),
            ("PrimaryUsagePage", .dict([("int", .int64(1))])),
            ("DeviceUsagePairs", .dict([("array", .array([.dict([("dictionary", .dict([
                ("DeviceUsage", .dict([("int", .int64(6))])),
                ("DeviceUsagePage", .dict([("int", .int64(1))])),
            ]))])]))])),
            ("Transport", .dict([("string", .string("USB"))])),
            ("ReportDescriptor", .dict([("data", .data(reportDescriptor))])),
            ("UniversalControlVirtualService", .dict([("bool", .bool(true))])),
            ("_ServiceID", .dict([("uint", .uint64(requestedServiceID))])),
        ])
        return .dict([
            ("featureIdentifier", .string(feature)),
            ("messageType", .string("Request")),
            ("payload", .dict([("createService", .dict([("_0", .dict([
                ("DeviceUsagePairs", .array([pair])),
                ("PrimaryUsage", .uint64(6)),
                ("PrimaryUsagePage", .uint64(1)),
                ("Product", .string(product)),
                ("ProductID", .int64(0x0250)),
                ("VendorID", .int64(0x05AC)),
                ("_CoreDevice_codablePropertyStorage", storage),
                ("_ServiceID", .uint64(requestedServiceID)),
            ]))]))])),
        ])
    }

    /// Declares a Generic Desktop keyboard (modifier byte + 6-key array + LEDs). The bitmap reports don't follow it;
    /// dtuhidd accepts that, as it does from Universal Control. Its job is to make iOS see a keyboard.
    static let reportDescriptor = Data([
        0x05, 0x01, 0x09, 0x06, 0xA1, 0x01,
        0x05, 0x07, 0x19, 0xE0, 0x29, 0xE7, 0x15, 0x00, 0x25, 0x01, 0x95, 0x08, 0x75, 0x01, 0x81, 0x02,
        0x95, 0x01, 0x75, 0x08, 0x81, 0x01,
        0x05, 0x07, 0x19, 0x00, 0x29, 0xFF, 0x15, 0x00, 0x26, 0xFF, 0x00, 0x95, 0x06, 0x75, 0x08, 0x81, 0x00,
        0x05, 0x08, 0x19, 0x01, 0x29, 0x05, 0x15, 0x00, 0x25, 0x01, 0x95, 0x05, 0x75, 0x01, 0x91, 0x02,
        0x95, 0x01, 0x75, 0x03, 0x91, 0x01,
        0xC0,
    ])

    // MARK: Keys

    static let leftShift: UInt8 = 0xE1
    /// Left GUI (Command). Rides the same 240-bit usage bitmap as leftShift (both are page-7 usages < 240), so the
    /// virtual keyboard can send ⌘V to paste non-ASCII characters the iPhone has no key for.
    static let leftCommand: UInt8 = 0xE3
    /// HID usage for the physical V key (0x04 + index of 'v'), used with leftCommand to trigger paste.
    static let keyV: UInt8 = 0x19
    static let namedKeys: [String: UInt8] = [
        "backspace": 0x2A, "enter": 0x28, "tab": 0x2B, "escape": 0x29,
        "right": 0x4F, "left": 0x50, "down": 0x51, "up": 0x52,
    ]

    /// (usage, needs Shift) for a character on a US layout; nil for anything else.
    static func usage(for character: Character) -> (UInt8, Bool)? { asciiMap[character] }

    /// The HID usage for a Mac virtual key code — the physical key position, independent of layout. Sending the
    /// position and letting the iPhone apply its OWN keyboard layout is how £, @, " and the rest come out right on a
    /// non‑US Mac keyboard (a US character map would send the wrong key or drop £ entirely). nil for keys that aren't
    /// a printable position (handled elsewhere, or no iPhone equivalent).
    static func usage(forKeyCode keyCode: UInt16) -> UInt8? { keyCodeMap[keyCode] }

    private static let keyCodeMap: [UInt16: UInt8] = [
        // letters (kVK_ANSI_A … Z) -> usage 0x04 … 0x1D
        0: 0x04, 11: 0x05, 8: 0x06, 2: 0x07, 14: 0x08, 3: 0x09, 5: 0x0A, 4: 0x0B, 34: 0x0C, 38: 0x0D,
        40: 0x0E, 37: 0x0F, 46: 0x10, 45: 0x11, 31: 0x12, 35: 0x13, 12: 0x14, 15: 0x15, 1: 0x16, 17: 0x17,
        32: 0x18, 9: 0x19, 13: 0x1A, 7: 0x1B, 16: 0x1C, 6: 0x1D,
        // digit row (1 … 0) -> 0x1E … 0x27
        18: 0x1E, 19: 0x1F, 20: 0x20, 21: 0x21, 23: 0x22, 22: 0x23, 26: 0x24, 28: 0x25, 25: 0x26, 29: 0x27,
        // space and punctuation
        49: 0x2C, 27: 0x2D, 24: 0x2E, 33: 0x2F, 30: 0x30, 42: 0x31, 41: 0x33, 39: 0x34, 50: 0x35,
        43: 0x36, 47: 0x37, 44: 0x38,
        // the extra key next to left-shift on UK/ISO keyboards (§/±, non-US backslash)
        10: 0x64,
    ]

    private static let asciiMap: [Character: (UInt8, Bool)] = {
        var map: [Character: (UInt8, Bool)] = [:]
        for (i, c) in "abcdefghijklmnopqrstuvwxyz".enumerated() {
            map[c] = (0x04 + UInt8(i), false)
            map[Character(c.uppercased())] = (0x04 + UInt8(i), true)
        }
        for (i, c) in "1234567890".enumerated() { map[c] = (0x1E + UInt8(i), false) }
        for (i, c) in "!@#$%^&*()".enumerated() { map[c] = (0x1E + UInt8(i), true) }
        let rest: [(Character, UInt8, Bool)] = [
            (" ", 0x2C, false), ("\t", 0x2B, false), ("\n", 0x28, false),
            ("-", 0x2D, false), ("_", 0x2D, true), ("=", 0x2E, false), ("+", 0x2E, true),
            ("[", 0x2F, false), ("{", 0x2F, true), ("]", 0x30, false), ("}", 0x30, true),
            ("\\", 0x31, false), ("|", 0x31, true), (";", 0x33, false), (":", 0x33, true),
            ("'", 0x34, false), ("\"", 0x34, true), ("`", 0x35, false), ("~", 0x35, true),
            (",", 0x36, false), ("<", 0x36, true), (".", 0x37, false), (">", 0x37, true),
            ("/", 0x38, false), ("?", 0x38, true),
        ]
        for (c, u, s) in rest { map[c] = (u, s) }
        return map
    }()
}

/// The `startmediastream` request: a video stream of display 1 to an address in the tunnel. Its negotiator offer is
/// a binary plist holding small hand-built protobufs, as AVConference builds them (layout from pymobiledevice3's
/// media_stream_offer, itself from captures of Xcode).
enum MediaStream {
    /// `receiverPort`: where the video goes. The keyboard passes none: nothing listens there and the packets are
    /// dropped. `h264Only`: offer only the codec bank that makes the phone send H.264 (the Wi-Fi picture: every Mac
    /// decodes it in hardware).
    static func videoRequest(tunnel: UserTunnel, receiverPort: UInt16? = nil, h264Only: Bool = false) -> XPC {
        let offer = negotiatorOffer(callID: UUID().uuidString, sessionID: UInt32.random(in: 0...UInt32.max), h264Only: h264Only)
        return .dict([
            ("clientSupportedFeatures", .uint64(140)),
            ("direction", .string("output")),
            ("negotiatorOffer", .data(offer)),
            ("options", .dict([
                ("AVCMediaStreamNegotiatorAccessNetworkType", .dict([("int", .int64(1))])),
                ("AVCMediaStreamNegotiatorTransportProtocolType", .dict([("int", .int64(2))])),
                ("CoreDeviceVideoDisplayMode", .dict([("string", .string("DisplayByID"))])),
                ("VideoStreamForDisplayID", .dict([("int", .int64(1))])),
                ("avcMediaStreamOptionClientSessionID", .dict([("uuid", .uuid(UUID()))])),
            ])),
            ("receiverIP", .string(tunnel.localAddressText)),
            ("receiverPort", .uint64(UInt64(receiverPort ?? UInt16.random(in: 50000...60000)))),
            ("senderIP", .string(tunnel.serverAddressText)),
            ("timeout", .uint64(20)),
            ("type", .string("video")),
        ])
    }

    static func negotiatorOffer(callID: String, sessionID: UInt32, h264Only: Bool = false) -> Data {
        var endpoint = Proto.varint(1, 0)
        endpoint += Proto.varint(2, 1)
        endpoint += Proto.string(3, "Mac15,9")
        endpoint += Proto.string(4, "2205.3.1")
        endpoint += Proto.string(5, "25F80")
        let offer: [String: Any] = [
            "avcMediaStreamOptionRemoteEndpointInfo": endpoint,
            "avcMediaStreamNegotiatorMode": 5,   // video
            "avcMediaStreamNegotiatorMediaBlob": zlibCompress(mediaBlob(sessionID: sessionID, h264Only: h264Only)),
            "avcMediaStreamOptionCallID": callID.uppercased(),
        ]
        return (try? PropertyListSerialization.data(fromPropertyList: offer, format: .binary, options: 0)) ?? Data()
    }

    /// The bank labels follow pymobiledevice3, which has them the wrong way round: measured on iOS 27, the bank with
    /// payload type 123 makes the phone send H.264 and the one with 100 makes it send HEVC. Offered both, it picks HEVC.
    static func mediaBlob(sessionID: UInt32, h264Only: Bool = false) -> Data {
        func resEntry(_ pair: UInt64) -> Data {
            var d = Proto.varint(1, 1)
            d += Proto.varint(2, pair)
            d += Proto.varint(3, 50115)
            d += Proto.varint(4, 0)
            return d
        }
        func codecBank(_ payloadType: UInt64, _ features: String, _ f4: UInt64, pairs: Int) -> Data {
            var body = Proto.varint(1, payloadType)
            for i in 0..<pairs { body += Proto.bytes(2, resEntry(UInt64(1 + i % 2))) }
            body += Proto.string(3, features)
            body += Proto.varint(4, f4)
            return body
        }
        var video = Proto.tag(1, 0)
        video += Proto.paddedVarint(UInt64(sessionID), width: 5)
        video += Proto.varint(2, 0)                                        // allowRTCPFB
        video += Proto.bytes(3, codecBank(123, "FLS;SW:1;", 1, pairs: 4))   // "HEVC": H.264 in fact
        if !h264Only { video += Proto.bytes(3, codecBank(100, "FLS;SW:1;", 14, pairs: 2)) }  // "AVC": HEVC in fact
        video += Proto.varint(7, 0)                                        // ltrpEnabled
        video += Proto.varint(8, 63)
        video += Proto.varint(10, 1)                                       // fecEnabled
        video += Proto.varint(12, 1)
        let tiers: [(UInt64, UInt64, UInt64?)] = [
            (4074, 0, 16384), (0, 75_000_000, 524_288), (0, 40_000_000, 12288), (16, 4100, nil), (0, 20_000_000, 98304),
            (4, 6500, nil), (0, 6_000_000, 131_072), (0, 100_000_000, 1_048_576), (0, 60_000_000, 262_144), (1, 299, nil),
        ]
        var blob = Proto.varint(1, 1)
        blob += Proto.varint(2, 1)
        blob += Proto.bytes(5, video)
        blob += Proto.string(6, "Viceroy 1.7.0")
        blob += Proto.varint(8, 0)
        for (a, b, c) in tiers {
            var body = Proto.varint(1, a)
            body += Proto.varint(2, b)
            if let c { body += Proto.varint(3, c) }
            blob += Proto.bytes(9, body)
        }
        blob += Proto.varint(13, 17_137_042_128_614_416_384)
        blob += Proto.varint(14, 2)
        blob += Proto.varint(16, 0)
        blob += Proto.varint(18, 1)
        return blob
    }

    /// zlib format (header, raw deflate, Adler-32), as Python's zlib.compress makes it.
    static func zlibCompress(_ data: Data) -> Data {
        let capacity = data.count + 1024
        var out = [UInt8](repeating: 0, count: capacity)
        let n = data.withUnsafeBytes { src in
            compression_encode_buffer(&out, capacity, src.bindMemory(to: UInt8.self).baseAddress!, data.count, nil, COMPRESSION_ZLIB)
        }
        var a: UInt32 = 1, b: UInt32 = 0
        for byte in data { a = (a + UInt32(byte)) % 65521; b = (b + a) % 65521 }
        let adler = b << 16 | a
        var result = Data([0x78, 0xDA])
        result.append(contentsOf: out[0..<n])
        result.append(contentsOf: [UInt8(adler >> 24), UInt8(adler >> 16 & 0xFF), UInt8(adler >> 8 & 0xFF), UInt8(adler & 0xFF)])
        return result
    }
}

/// Just enough protobuf writing for the offer.
enum Proto {
    static func rawVarint(_ value: UInt64) -> Data {
        var v = value, out = Data()
        repeat {
            let byte = UInt8(v & 0x7F)
            v >>= 7
            out.append(v != 0 ? byte | 0x80 : byte)
        } while v != 0
        return out
    }
    /// The same value padded with redundant continuation bytes to a fixed width, as Apple's offers write session ids.
    static func paddedVarint(_ value: UInt64, width: Int) -> Data {
        var raw = [UInt8](rawVarint(value))
        if raw.count > width { return paddedVarint(value & ((1 << (7 * UInt64(width))) - 1), width: width) }
        while raw.count < width { raw[raw.count - 1] |= 0x80; raw.append(0) }
        return Data(raw)
    }
    static func tag(_ field: UInt64, _ wire: UInt64) -> Data { rawVarint(field << 3 | wire) }
    static func varint(_ field: UInt64, _ value: UInt64) -> Data { tag(field, 0) + rawVarint(value) }
    static func bytes(_ field: UInt64, _ value: Data) -> Data { tag(field, 2) + rawVarint(UInt64(value.count)) + value }
    static func string(_ field: UInt64, _ value: String) -> Data { bytes(field, Data(value.utf8)) }
}
