import Foundation

/// lockdownd on the iPhone (port 62078 through usbmuxd): plist requests with a 4-byte big-endian length, switched to
/// TLS after StartSession. Only what the touch path needs: values, Developer Mode, and starting services.
/// Nothing here pairs or changes settings; it uses the pair record macOS saved when the phone was trusted.
final class Lockdown {
    static let port: UInt16 = 62078

    let device: USBMux.Device
    let pairRecord: [String: Any]
    private var stream: ByteStream

    init(device: USBMux.Device) throws {
        self.device = device
        pairRecord = try USBMux.readPairRecord(udid: device.udid)
        let socket = SocketStream(fd: try USBMux.connect(deviceID: device.deviceID, port: Self.port))
        stream = socket
        let type = try request(["Request": "QueryType"])
        guard type["Type"] as? String == "com.apple.mobile.lockdown" else { throw NativeError("lockdown: unexpected service") }

        guard let hostID = pairRecord["HostID"] as? String, let buid = pairRecord["SystemBUID"] as? String else {
            throw NativeError("lockdown: the pair record has no host id")
        }
        let session = try request(["Request": "StartSession", "HostID": hostID, "SystemBUID": buid])
        if let error = session["Error"] as? String { throw NativeError("lockdown: \(error) (unlock the iPhone and tap Trust)") }
        if session["EnableSessionSSL"] as? Bool == true {
            stream = try TLSStream(socket: socket, certificatePEM: try pem("HostCertificate"), privateKeyPEM: try pem("HostPrivateKey"))
        }
    }

    deinit { stream.close() }

    func close() { stream.close() }

    func pem(_ key: String) throws -> Data {
        if let data = pairRecord[key] as? Data { return data }
        if let text = pairRecord[key] as? String { return Data(text.utf8) }
        throw NativeError("lockdown: the pair record has no \(key)")
    }

    func value(domain: String? = nil, key: String? = nil) throws -> Any? {
        var message: [String: Any] = ["Request": "GetValue"]
        if let domain { message["Domain"] = domain }
        if let key { message["Key"] = key }
        let reply = try request(message)
        if let error = reply["Error"] as? String { throw NativeError("lockdown GetValue: \(error)") }
        return reply["Value"]
    }

    /// nil when this iOS doesn't report it.
    func developerModeEnabled() -> Bool? {
        (try? value(domain: "com.apple.security.mac.amfi", key: "DeveloperModeStatus")) as? Bool
    }

    struct Service { let port: UInt16; let ssl: Bool }

    func startService(_ name: String) throws -> Service {
        let reply = try request(["Request": "StartService", "Service": name])
        if let error = reply["Error"] as? String { throw NativeError("lockdown: can't start \(name): \(error)") }
        guard let port = reply["Port"] as? Int else { throw NativeError("lockdown: no port for \(name)") }
        return Service(port: UInt16(port), ssl: reply["EnableServiceSSL"] as? Bool ?? false)
    }

    /// Connects to a service lockdown started, with TLS when it asks for it.
    func connect(_ service: Service) throws -> ByteStream {
        let socket = SocketStream(fd: try USBMux.connect(deviceID: device.deviceID, port: service.port))
        guard service.ssl else { return socket }
        return try TLSStream(socket: socket, certificatePEM: try pem("HostCertificate"), privateKeyPEM: try pem("HostPrivateKey"))
    }

    // MARK: Wire format

    func request(_ message: [String: Any]) throws -> [String: Any] {
        var dict = message
        dict["Label"] = "Pocketpane"
        try Self.sendPlist(dict, on: stream)
        return try Self.receivePlist(from: stream)
    }

    static func sendPlist(_ dict: [String: Any], on stream: ByteStream) throws {
        let body = try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
        var length = UInt32(body.count).bigEndian
        try stream.write(Data(bytes: &length, count: 4) + body)
    }

    static func receivePlist(from stream: ByteStream) throws -> [String: Any] {
        let header = try stream.readExactly(4)
        let length = header.reduce(0) { $0 << 8 | Int($1) }
        guard length > 0, length < 16_000_000 else { throw NativeError("lockdown: bad reply length \(length)") }
        let body = try stream.readExactly(length)
        guard let dict = try PropertyListSerialization.propertyList(from: body, format: nil) as? [String: Any] else {
            throw NativeError("lockdown: reply is not a dictionary")
        }
        return dict
    }
}
