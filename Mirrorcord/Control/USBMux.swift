import Darwin
import Foundation

/// Minimal client for macOS's usbmuxd (the daemon Finder, Xcode and iTunes use to talk to iPhones over USB).
/// It only does two things: list paired devices, and open a TCP connection to a port on a device.
/// Nothing here pairs, unlocks or bypasses anything: the phone must already trust this Mac.
enum USBMux {
    struct Device: Equatable {
        let deviceID: Int
        let udid: String
        let connectionType: String   // "USB" or "Network"
        var productID: Int?          // USB's: the same for every iPhone, and another one for iPads
    }

    enum MuxError: LocalizedError {
        case socket(String)
        case protocolError(String)
        case refused(Int)

        var errorDescription: String? {
            switch self {
            case .socket(let s): return "usbmuxd: \(s)"
            case .protocolError(let s): return "usbmuxd protocol: \(s)"
            case .refused(let n): return n == 3 ? "the iPhone refused the connection (is the helper running?)" : "usbmuxd refused (code \(n))"
            }
        }
    }

    static let socketPath = "/var/run/usbmuxd"

    static func listDevices() throws -> [Device] {
        let fd = try openSocket()
        defer { close(fd) }
        try send(fd, ["MessageType": "ListDevices"])
        let reply = try receive(fd)
        guard let list = reply["DeviceList"] as? [[String: Any]] else { throw MuxError.protocolError("no DeviceList") }
        return list.compactMap { entry in
            guard let props = entry["Properties"] as? [String: Any],
                  let id = (props["DeviceID"] as? Int) ?? (entry["DeviceID"] as? Int) else { return nil }
            return Device(deviceID: id,
                          udid: props["SerialNumber"] as? String ?? "",
                          connectionType: props["ConnectionType"] as? String ?? "USB",
                          productID: props["ProductID"] as? Int)
        }
    }

    /// The device on USB that a capture device's unique ID belongs to. On an iPhone that ID is the UDID; an iPad's can be
    /// something else, so when nothing matches, it's the only device that's plugged in, not counting iPhones.
    static func captured(uniqueID: String, among devices: [Device]) -> Device? {
        let usb = devices.filter { $0.connectionType == "USB" }
        let wanted = RemoteControl.normalize(uniqueID)
        if let match = usb.first(where: { RemoteControl.normalize($0.udid) == wanted }) { return match }
        let others = usb.count > 1 ? usb.filter { $0.productID != iPhoneProductID } : usb
        return others.count == 1 ? others[0] : nil
    }

    private static let iPhoneProductID = 0x12A8

    /// The pair record this Mac saved when the iPhone was trusted (certificates and the host key that lockdown's TLS
    /// needs). usbmuxd keeps it in a root-only folder and hands it to any local client that asks by UDID.
    static func readPairRecord(udid: String) throws -> [String: Any] {
        let fd = try openSocket()
        defer { close(fd) }
        try send(fd, ["MessageType": "ReadPairRecord", "PairRecordID": udid])
        let reply = try receive(fd)
        guard let data = reply["PairRecordData"] as? Data else {
            throw MuxError.protocolError("no pair record for this iPhone: unlock it and tap Trust")
        }
        guard let record = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw MuxError.protocolError("the pair record is not a dictionary")
        }
        return record
    }

    /// Returns a connected socket that now carries raw bytes to `port` on the device.
    static func connect(deviceID: Int, port: UInt16) throws -> Int32 {
        let fd = try openSocket()
        do {
            try send(fd, ["MessageType": "Connect", "DeviceID": deviceID, "PortNumber": Int(port.bigEndian)])
            let reply = try receive(fd)
            let code = reply["Number"] as? Int ?? -1
            guard code == 0 else { throw MuxError.refused(code) }
            // From here on the socket is a raw byte pipe: reads may block for as long as the peer is quiet.
            var noTimeout = timeval(tv_sec: 0, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &noTimeout, socklen_t(MemoryLayout<timeval>.size))
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    // MARK: Wire format: 16-byte little-endian header (length, version=1, type=8 plist, tag) + XML plist.

    private static func openSocket() throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw MuxError.socket("socket() failed: \(String(cString: strerror(errno)))") }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8CString)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: pathBytes.map { UInt8(bitPattern: $0) }.prefix(raw.count - 1))
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, len) }
        }
        guard result == 0 else {
            let message = String(cString: strerror(errno))
            close(fd)
            throw MuxError.socket("cannot reach \(socketPath): \(message)")
        }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        return fd
    }

    private static var tag: UInt32 = 0
    private static let tagLock = NSLock()

    private static func send(_ fd: Int32, _ message: [String: Any]) throws {
        var dict = message
        dict["ClientVersionString"] = "mirrorcord-1.0"
        dict["ProgName"] = "Mirrorcord"
        dict["kLibUSBMuxVersion"] = 3
        let body = try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
        tagLock.lock(); tag &+= 1; let thisTag = tag; tagLock.unlock()
        var header = Data()
        for value in [UInt32(16 + body.count), 1, 8, thisTag] {
            withUnsafeBytes(of: value.littleEndian) { header.append(contentsOf: $0) }
        }
        try writeAll(fd, header + body)
    }

    private static func receive(_ fd: Int32) throws -> [String: Any] {
        let header = try readExactly(fd, 16)
        let length = header.withUnsafeBytes { $0.load(fromByteOffset: 0, as: UInt32.self).littleEndian }
        guard length >= 16, length < 4_000_000 else { throw MuxError.protocolError("bad length \(length)") }
        let body = try readExactly(fd, Int(length) - 16)
        guard let plist = try PropertyListSerialization.propertyList(from: body, format: nil) as? [String: Any] else {
            throw MuxError.protocolError("reply is not a dictionary")
        }
        return plist
    }

    static func writeAll(_ fd: Int32, _ data: Data) throws {
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if n < 0 { if errno == EINTR { continue }; throw MuxError.socket("write: \(String(cString: strerror(errno)))") }
                offset += n
            }
        }
    }

    private static func readExactly(_ fd: Int32, _ count: Int) throws -> Data {
        var data = Data(count: count)
        var offset = 0
        try data.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            while offset < count {
                let n = Darwin.read(fd, raw.baseAddress!.advanced(by: offset), count - offset)
                if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) { throw NativeError("usbmuxd didn't answer in time", stalled: true) }
                if n < 0 { if errno == EINTR { continue }; throw MuxError.socket("read: \(String(cString: strerror(errno)))") }
                if n == 0 { throw MuxError.socket("connection closed") }
                offset += n
            }
        }
        return data
    }
}
