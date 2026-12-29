// Test tool for Mirrorcord's native touch path (no Python). Build:
//   swiftc -O tools/nativetouch/main.swift Mirrorcord/Native/*.swift Mirrorcord/Control/USBMux.swift -o build/nativetouch
// Usage:
//   nativetouch selftest     offline checks of the encoders (no iPhone needed)
//   nativetouch probe        connect over USB and list what the iPhone offers; sends no input
//   nativetouch tap X Y      one tap at X, Y (0...1, portrait panel coordinates); NATIVETOUCH_LOG=file saves the
//                            phone's input-daemon log lines from around the tap
//   nativetouch idle [SECONDS]  hold the touch connection open, sending nothing, and check it stays up
//   nativetouch button NAME  one press of home / lock / volumeUp / volumeDown
//   nativetouch ddi-status   what the iPhone says about the developer disk image (read-only)
//   nativetouch ddi-dry-run  download the image, read the nonce, get Apple's ticket; changes nothing on the iPhone
//   nativetouch ddi-mount    load the developer disk image (what the app does after an iPhone restart)
import CryptoKit
import Foundation

/// The app's logger writes to ~/Library/Logs/Mirrorcord.log; this tool prints instead.
enum Log {
    static func info(_ message: String) { print("log: \(message)") }
    static func error(_ message: String) { print("log: ERROR \(message)") }
}

setvbuf(stdout, nil, _IONBF, 0)
let args = Array(CommandLine.arguments.dropFirst())

func fail(_ message: String) -> Never {
    print("FAIL \(message)")
    exit(1)
}

func selftest() {
    // XPC round trip, including padding of odd-length strings and keys.
    let message: XPC = .dict([
        ("messageType", .string("IndigoDigitizerEvent")),
        ("payload", .dict([("pointOne", .dict([("x", .double(0.5)), ("y", .double(0.25))])), ("eventType", .uint64(1))])),
        ("odd", .array([.bool(true), .int64(-3), .data(Data([1, 2, 3])), .uuid(UUID()), .null, .string("é")])),
    ])
    let wrapped = XPCWrapper(flags: [.alwaysSet, .dataPresent], messageID: 7, payload: message).encoded()
    guard let (parsed, used) = try? XPCWrapper.parse(wrapped), used == wrapped.count, parsed.payload == message,
          parsed.messageID == 7 else { fail("XPC round trip") }
    guard wrapped.count % 4 == 0 else { fail("XPC alignment") }
    // An empty dictionary is 12 bytes after the 8-byte payload header, as the device expects.
    guard XPCWrapper(flags: [.alwaysSet], messageID: 0, payload: .dict([])).encoded().count == 24 + 20 else { fail("empty dict size") }

    // TCP checksum: a packet whose checksum is folded back in must sum to 0xFFFF.
    let a = UserTunnel.ipv6("fd00::2")!, b = UserTunnel.ipv6("fd00::1")!
    let packet = TCPSegment.packet(from: a, to: b, sourcePort: 50000, destinationPort: 58783, seq: 1, ack: 2,
                                   flags: TCPSegment.ack | TCPSegment.psh, window: 65535, payload: Data("hello".utf8))
    let tcp = [UInt8](packet.dropFirst(40))
    var sum: UInt32 = 0
    for chunk in [a, b, [0, 0, 0, UInt8(tcp.count), 0, 0, 0, 6], tcp] {
        var i = 0
        while i < chunk.count { sum &+= UInt32(chunk[i]) << 8 | (i + 1 < chunk.count ? UInt32(chunk[i + 1]) : 0); i += 2 }
    }
    while sum >> 16 != 0 { sum = (sum & 0xFFFF) + (sum >> 16) }
    guard sum == 0xFFFF else { fail(String(format: "TCP checksum (0x%x)", sum)) }
    guard let segment = TCPSegment(packet.dropFirst(40)), segment.payload == Data("hello".utf8), segment.seq == 1 else {
        fail("TCP parse")
    }
    // A file announcement round-trips, and its stream preamble carries the transfer id.
    let announce: XPC = .dict([("argv", .dict([("image", .fileTransfer(id: 1, size: 17_239_040))]))])
    guard (try? XPC.decode(announce.encoded())) == announce else { fail("XPC file transfer round trip") }
    // Restore-request rules: a matching condition adds its action; 255 means "leave it".
    let ruled = DeveloperImage.applyRestoreRequestRules(["Digest": Data()], parameters: ["ApProductionMode": true, "ApSecurityMode": true],
        rules: [["Conditions": ["ApRawProductionMode": true, "ApRawSecurityMode": true], "Actions": ["EPRO": true, "ESEC": true]],
                ["Conditions": ["ApRawProductionMode": false], "Actions": ["EPRO": false]],
                ["Conditions": ["ApRawSecurityMode": true], "Actions": ["XXXX": 255]]])
    guard ruled["EPRO"] as? Bool == true, ruled["ESEC"] as? Bool == true, ruled["XXXX"] == nil else { fail("restore request rules: \(ruled)") }
    guard DeveloperImage.number("0xFF10") == 0xFF10, DeveloperImage.number(NSNumber(value: 4)) == 4 else { fail("numbers") }
    // The keyboard path's bytes match pymobiledevice3's (reference values printed from it).
    func sha(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined().prefix(16).description }
    let blob = MediaStream.mediaBlob(sessionID: 0x1234_5678)
    guard blob.count == 273, sha(blob) == "7996d120277c426f" else { fail("media blob \(blob.count) \(sha(blob))") }
    guard sha(VirtualKeyboard.reportDescriptor) == "a1ba560f93538ef8" else { fail("keyboard descriptor") }
    let report = VirtualKeyboard.report([0x04, 0xE1], timestamp: 0x0304_0506_0708)
    guard report.map({ String(format: "%02x", $0) }).joined() == "011000000000000000000000000000000000000000000000000000000002000807060504030000" else { fail("keyboard report") }
    // NATIVETOUCH_ZLIB=file saves the compressed blob, to check it with another zlib (header and Adler-32 included).
    if let path = ProcessInfo.processInfo.environment["NATIVETOUCH_ZLIB"] {
        try? MediaStream.zlibCompress(blob).write(to: URL(fileURLWithPath: path))
    }
    print("UUID for this Mac's handshakes: \(ServiceDiscovery.hostUUID().uuidString.prefix(8))…")
    print("PASS selftest")
}

func probe() -> NativeDevice {
    let start = Date()
    let device: NativeDevice
    do { device = try NativeDevice() } catch { fail("\(error)") }
    for (step, seconds) in device.timings { print(String(format: "  %-9@ %.2fs", step as NSString, seconds)) }
    print(String(format: "connected in %.2fs", Date().timeIntervalSince(start)))
    let version = (try? device.lockdown.value(key: "ProductVersion")) as? String ?? "?"
    print("iOS \(version), Developer Mode \((try? device.lockdown.developerModeEnabled()).map { $0 ? "on" : "off" } ?? "unknown")")
    print("\(device.discovery.services.count) services; touch service \(device.has(IndigoHID.serviceName) ? "present" : "MISSING (developer disk image not mounted)")")
    return device
}

/// Collects the phone's syslog lines (syslog_relay: plain text, lines end in newline or NUL) on a background thread.
final class LogCollector {
    private let lock = NSLock()
    private var collected: [String] = []
    var lines: [String] { lock.lock(); defer { lock.unlock() }; return collected }
    init(_ stream: ByteStream) {
        Thread {
            var pending = Data()
            while let chunk = try? stream.read(max: 65536), !chunk.isEmpty {
                pending.append(chunk)
                while let end = pending.firstIndex(where: { $0 == 10 || $0 == 0 }) {
                    let line = String(decoding: pending[pending.startIndex..<end], as: UTF8.self)
                    pending = Data(pending[(end + 1)...])
                    if !line.isEmpty { self.lock.lock(); self.collected.append(line); self.lock.unlock() }
                }
            }
        }.start()
    }
}

switch args.first {
case "selftest":
    selftest()
case "probe":
    let device = probe()
    if device.has(IndigoHID.serviceName) {
        let t = Date()
        do { let hid = try IndigoHID(device: device); hid.close() } catch { fail("touch service: \(error)") }
        print(String(format: "touch service opened in %.3fs (nothing sent)", Date().timeIntervalSince(t)))
    }
    device.close()
    print("PASS probe")
case "tap":
    guard args.count == 3, let x = Double(args[1]), let y = Double(args[2]), (0...1).contains(x), (0...1).contains(y) else {
        fail("usage: nativetouch tap X Y   (0...1)")
    }
    let device = probe()
    // Read-only evidence: the phone's own log around the tap, filtered to its input daemons.
    let relay: ByteStream
    do { relay = try device.lockdown.connect(try device.lockdown.startService("com.apple.syslog_relay")) } catch { fail("syslog: \(error)") }
    let logged = LogCollector(relay)
    Thread.sleep(forTimeInterval: 0.5)
    do {
        let hid = try IndigoHID(device: device)
        let t = Date()
        try hid.touch(.down, x: x, y: y)
        Thread.sleep(forTimeInterval: 0.05)
        try hid.touch(.up, x: x, y: y)
        print(String(format: "tap sent at (%.2f, %.2f) in %.1f ms", x, y, Date().timeIntervalSince(t) * 1000))
        hid.close()
    } catch { fail("tap: \(error)") }
    Thread.sleep(forTimeInterval: 1.5)
    relay.close()
    let lines = logged.lines.filter { $0.contains("dtuhidd") || ($0.contains("backboardd") && $0.range(of: "touch|digitizer|hid", options: [.regularExpression, .caseInsensitive]) != nil) }
    print("phone log: \(lines.count) input-daemon lines during the tap")
    if let path = ProcessInfo.processInfo.environment["NATIVETOUCH_LOG"] {   // the full lines, for a closer look
        try? lines.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
        print("  saved to \(path)")
    }
    let events = lines.filter { $0.range(of: "event|digitizer|drop|auth|gate", options: [.regularExpression, .caseInsensitive]) != nil }
    for line in events.prefix(12) { print("  " + String(line.split(separator: ">: ", maxSplits: 1).last ?? "").prefix(150)) }
    device.close()
    print("PASS tap")
case "idle":
    // Keeps the touch connection open without sending anything, to check the phone doesn't drop it.
    let seconds = Int(args.count > 1 ? args[1] : "90") ?? 90
    let device = probe()
    do {
        let hid = try IndigoHID(device: device)
        for t in stride(from: 15, through: seconds, by: 15) {
            Thread.sleep(forTimeInterval: 15)
            print("after \(t)s idle: touch connection \(hid.isOpen ? "open" : "DROPPED"), service list \(device.discovery.connection.isOpen ? "open" : "DROPPED")")
            if !hid.isOpen { fail("the iPhone dropped the idle touch connection") }
        }
        hid.close()
    } catch { fail("idle: \(error)") }
    device.close()
    print("PASS idle")
case "button":
    guard args.count == 2, IndigoHID.buttons[args[1]] != nil else { fail("usage: nativetouch button home|lock|volumeUp|volumeDown") }
    let device = probe()
    do {
        let hid = try IndigoHID(device: device)
        try hid.button(args[1], down: true)
        Thread.sleep(forTimeInterval: 0.05)
        try hid.button(args[1], down: false)
        print("\(args[1]) pressed")
        hid.close()
    } catch { fail("button: \(error)") }
    device.close()
    print("PASS button")
case "stream-status":
    // Whether the iPhone has a media stream running (the keyboard's, or anyone's). Read-only.
    let device = probe()
    do {
        let connection = try device.open(VirtualKeyboard.displayServiceName)
        let status = try CoreDevice.invoke(connection, feature: "com.apple.coredevice.feature.getmediastreamserverstatus",
                                           action: "com.apple.coredevice.action.mediastreamstatus")
        print("media stream server: \(status)")
        connection.close()
    } catch { fail("stream-status: \(error)") }
    device.close()
    print("PASS stream-status")
case "ddi-status":
    let device = probe()
    do {
        print("cryptexd features: \(device.discovery.features(of: Cryptexd.serviceName))")
        let cryptexd = Cryptexd(device)
        print("DDI cryptex installed: \(try cryptexd.installedDDI() ?? "no")")
        let mounter = try ImageMounter(device.lockdown)
        print("image mounter says Personalized mounted: \(try mounter.isMounted("Personalized"))")
        mounter.close()
        let ids = try cryptexd.personalizationIdentifiers()
        print("personalization identifiers: \(ids.entries.map(\.0).sorted().joined(separator: ", ")) (values not shown)")
        print("cryptex nonce (handle 4): \(try cryptexd.nonce(handle: 4).count) bytes")
    } catch { fail("ddi-status: \(error)") }
    device.close()
    print("PASS ddi-status")
case "ddi-dry-run", "ddi-mount":
    let device = probe()
    let started = Date()
    do {
        try DeveloperImage.mount(device, dryRun: args[0] == "ddi-dry-run") { print("status: \($0)") }
    } catch { fail("\(args[0]): \(error)") }
    device.close()
    print(String(format: "PASS %@ in %.1fs", args[0], Date().timeIntervalSince(started)))
default:
    print("usage: nativetouch selftest | probe | tap X Y | button NAME | ddi-status | ddi-dry-run | ddi-mount")
    exit(2)
}
