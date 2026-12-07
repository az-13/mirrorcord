// Test tool for Pocketpane's native touch path (no Python). Build:
//   swiftc -O tools/nativetouch/main.swift Pocketpane/Native/*.swift Pocketpane/Control/USBMux.swift -o build/nativetouch
// Usage:
//   nativetouch selftest     offline checks of the encoders (no iPhone needed)
//   nativetouch probe        connect over USB and list what the iPhone offers; sends no input
//   nativetouch tap X Y      one tap at X, Y (0...1, portrait panel coordinates)
import Foundation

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
    print("iOS \(version), Developer Mode \(device.lockdown.developerModeEnabled().map { $0 ? "on" : "off" } ?? "unknown")")
    print("\(device.discovery.services.count) services; touch service \(device.has(IndigoHID.serviceName) ? "present" : "MISSING (developer disk image not mounted)")")
    return device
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
    do {
        let hid = try IndigoHID(device: device)
        let t = Date()
        try hid.touch(.down, x: x, y: y)
        Thread.sleep(forTimeInterval: 0.05)
        try hid.touch(.up, x: x, y: y)
        print(String(format: "tap sent at (%.2f, %.2f) in %.1f ms", x, y, Date().timeIntervalSince(t) * 1000))
        hid.close()
    } catch { fail("tap: \(error)") }
    device.close()
    print("PASS tap")
default:
    print("usage: nativetouch selftest | probe | tap X Y")
    exit(2)
}
