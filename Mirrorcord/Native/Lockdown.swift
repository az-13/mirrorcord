import Foundation

/// How Mirrorcord reaches ports on the iPhone: through usbmuxd over the cable, or straight over Wi-Fi.
enum PhoneLink {
    case usb(USBMux.Device)
    case wifi(WiFiAddress)

    var isWiFi: Bool { if case .wifi = self { return true }; return false }

    /// A connected socket to `port` on the phone.
    func connect(port: UInt16, timeout: TimeInterval = 6) throws -> Int32 {
        switch self {
        case .usb(let device): return try USBMux.connect(deviceID: device.deviceID, port: port)
        case .wifi(let address): return try address.connect(port: port, timeout: timeout)
        }
    }
}

/// lockdownd on the iPhone (port 62078, through usbmuxd or over Wi-Fi): plist requests with a 4-byte big-endian
/// length, switched to TLS after StartSession. Only what Mirrorcord needs: values, Developer Mode, and starting
/// services. Nothing here pairs; it uses the pair record macOS saved when the phone was trusted. The one setting it
/// can change is "Show this iPhone when on Wi-Fi", and only when the user clicks to turn it on.
final class Lockdown {
    static let port: UInt16 = 62078
    /// Seconds a request waits for its answer.
    private static let readTimeout = 30
    /// Seconds a write to any service waits for the iPhone to take something. It counts anew when part of it went, so
    /// a large write can take a few times that to fail. Over Wi-Fi the socket has a shorter one.
    private static let writeTimeout = 30

    let link: PhoneLink
    let udid: String
    let pairRecord: [String: Any]
    private let requestLock = NSRecursiveLock(), streamLock = NSLock()
    private var currentStream: ByteStream
    private var closed = false
    /// An answer didn't come in time. If it still came, it would be taken for the next question's, so that one gets a
    /// new session.
    private var needsNewSession = false
    private var stream: ByteStream {
        get { streamLock.lock(); defer { streamLock.unlock() }; return currentStream }
        set {
            streamLock.lock(); currentStream = newValue; let closed = closed; streamLock.unlock()
            if closed { newValue.close() }
        }
    }

    convenience init(device: USBMux.Device) throws {
        try self.init(link: .usb(device), udid: device.udid)
    }

    /// Over Wi-Fi the address may belong to another iPhone (or an iPad) on the same network: `checkUDID` makes sure
    /// it is this one before the session starts.
    init(link: PhoneLink, udid: String, pairRecord: [String: Any]? = nil, checkUDID: Bool = false) throws {
        self.link = link
        self.udid = udid
        self.pairRecord = try pairRecord ?? USBMux.readPairRecord(udid: udid)
        let socket = SocketStream(fd: try link.connect(port: Self.port))
        currentStream = socket
        try startSession(on: socket, checkUDID: checkUDID)
    }

    private func startSession(on socket: SocketStream, checkUDID: Bool) throws {
        // A phone that went away, or is too busy to answer, must not hang a read forever.
        socket.setReadTimeout(link.isWiFi ? 8 : Self.readTimeout)
        if !link.isWiFi { socket.setWriteTimeout(Self.writeTimeout) }
        let type = try request(["Request": "QueryType"])
        guard type["Type"] as? String == "com.apple.mobile.lockdown" else { throw NativeError("lockdown: unexpected service") }
        // Over USB lockdown names the device before a session starts; over Wi-Fi only after (a different phone
        // usually refuses the session already, since it doesn't know this Mac's host ID).
        var checkAfterSession = false
        if checkUDID {
            let reply = try request(["Request": "GetValue", "Key": "UniqueDeviceID"])
            if let found = reply["Value"] as? String {
                guard RemoteControl.normalize(found) == RemoteControl.normalize(udid) else {
                    throw NativeError("lockdown: a different device answered at that address")
                }
            } else {
                checkAfterSession = true
            }
        }

        guard let hostID = self.pairRecord["HostID"] as? String, let buid = self.pairRecord["SystemBUID"] as? String else {
            throw NativeError("lockdown: the pair record has no host id")
        }
        let session = try request(["Request": "StartSession", "HostID": hostID, "SystemBUID": buid])
        if let error = session["Error"] as? String { throw NativeError("lockdown: \(error) (unlock the iPhone and tap Trust)") }
        if session["EnableSessionSSL"] as? Bool == true {
            let tls = try TLSStream(socket: socket, certificatePEM: try pem("HostCertificate"), privateKeyPEM: try pem("HostPrivateKey"))
            tls.setReadTimeout(Self.readTimeout)
            stream = tls
        }
        if checkAfterSession {
            guard let found = try value(key: "UniqueDeviceID") as? String,
                  RemoteControl.normalize(found) == RemoteControl.normalize(udid) else {
                stream.close()
                throw NativeError("lockdown: a different device answered at that address")
            }
        }
    }

    /// The phone's "Show this iPhone when on Wi-Fi" switch (Finder's "Show this iPhone when on Wi-Fi"). A phone where
    /// it has never been set answers MissingValue instead of false: that is off too. nil when the phone doesn't say.
    func wifiConnectionsEnabled() -> Bool? {
        guard let reply = try? request(["Request": "GetValue", "Domain": "com.apple.mobile.wireless_lockdown",
                                        "Key": "EnableWifiConnections"]) else { return nil }
        if reply["Error"] as? String == "MissingValue" { return false }
        return reply["Value"] as? Bool
    }

    /// Turns that switch on. Only ever called when the user clicks the button that says so.
    func enableWiFiConnections() throws {
        let reply = try request(["Request": "SetValue", "Domain": "com.apple.mobile.wireless_lockdown",
                                 "Key": "EnableWifiConnections", "Value": true])
        if let error = reply["Error"] as? String { throw NativeError("lockdown SetValue: \(error)") }
    }

    deinit { stream.close() }

    /// Doesn't wait for a request that's under way: that fails then.
    func close() {
        streamLock.lock(); closed = true; streamLock.unlock()
        stream.close()
    }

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

    /// Connects to a service lockdown started, with TLS when it asks for it. `readTimeout` (seconds) bounds reads on
    /// the returned stream so a service that stops answering fails instead of hanging forever; nil (the default) keeps
    /// the wait-forever behaviour that long-lived services like the heartbeat rely on.
    func connect(_ service: Service, readTimeout: Int? = nil) throws -> ServiceStream {
        let socket = SocketStream(fd: try link.connect(port: service.port))
        if !link.isWiFi { socket.setWriteTimeout(Self.writeTimeout) }
        guard service.ssl else {
            if let readTimeout { socket.setReadTimeout(readTimeout) }
            return socket
        }
        let tls = try TLSStream(socket: socket, certificatePEM: try pem("HostCertificate"), privateKeyPEM: try pem("HostPrivateKey"))
        if let readTimeout { tls.setReadTimeout(readTimeout) }
        return tls
    }

    // MARK: Wire format

    func request(_ message: [String: Any]) throws -> [String: Any] {
        requestLock.lock(); defer { requestLock.unlock() }
        do {
            if needsNewSession {
                Log.info("lockdown: the iPhone answered too late; starting a new session")
                let socket = SocketStream(fd: try link.connect(port: Self.port))
                stream = socket
                needsNewSession = false
                try startSession(on: socket, checkUDID: link.isWiFi)
            }
            var dict = message
            dict["Label"] = "Mirrorcord"
            try Self.sendPlist(dict, on: stream)
            return try Self.receivePlist(from: stream)
        } catch {
            needsNewSession = true
            stream.close()
            throw error
        }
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
