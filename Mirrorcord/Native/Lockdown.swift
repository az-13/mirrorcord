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

    /// What a device on USB is called. lockdown says that without a session too, so also when it's locked since a restart or
    /// doesn't trust this Mac.
    static func name(of device: USBMux.Device) -> String? {
        guard let lockdown = try? Lockdown(withoutSession: device) else { return nil }
        defer { lockdown.close() }
        return (try? lockdown.value(key: "DeviceName")) as? String
    }

    private init(withoutSession device: USBMux.Device) throws {
        link = .usb(device)
        udid = device.udid
        pairRecord = [:]
        let socket = SocketStream(fd: try link.connect(port: Self.port))
        socket.setReadTimeout(5)
        currentStream = socket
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
    func wifiConnectionsEnabled() throws -> Bool? {
        let reply = try answer(domain: "com.apple.mobile.wireless_lockdown", key: "EnableWifiConnections")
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
        let reply = try answer(domain: domain, key: key)
        if let error = reply["Error"] as? String { throw NativeError("lockdown GetValue: \(error)") }
        return reply["Value"]
    }

    /// The device's whole reply, with "Value" or "Error" in it. Throws only when it doesn't answer at all.
    private func answer(domain: String? = nil, key: String? = nil) throws -> [String: Any] {
        var message: [String: Any] = ["Request": "GetValue"]
        if let domain { message["Domain"] = domain }
        if let key { message["Key"] = key }
        return try request(message)
    }

    /// Which iOS the device runs; nil when it doesn't say.
    func system() throws -> PhoneSystem? {
        guard let version = try answer(key: "ProductVersion")["Value"] as? String else { return nil }
        return PhoneSystem(version: version, isPad: try answer(key: "DeviceClass")["Value"] as? String == "iPad")
    }

    /// What a device on the cable still needs before it can be mirrored over Wi-Fi, in the order the user meets it.
    enum MissingForWiFi: Equatable { case newerSystem(PhoneSystem), developerMode, wifiSwitch }

    /// nil when nothing is missing. What the device doesn't say isn't held against it, but one that stops answering
    /// (it's restarting, or the cable came loose) throws: then nothing is known yet.
    func missingForWiFi() throws -> MissingForWiFi? {
        if let system = try system(), system.wifiProblem != nil { return .newerSystem(system) }
        if try developerModeEnabled() == false { return .developerMode }
        return try wifiConnectionsEnabled() == false ? .wifiSwitch : nil
    }

    /// nil when this iOS doesn't report it.
    func developerModeEnabled() throws -> Bool? {
        try answer(domain: "com.apple.security.mac.amfi", key: "DeveloperModeStatus")["Value"] as? Bool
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

/// The iOS or iPadOS on a device, and what Mirrorcord can do with it.
struct PhoneSystem: Equatable {
    let version: String
    let isPad: Bool

    var device: String { isPad ? "iPad" : "iPhone" }
    /// "iOS 26.7.5"
    var name: String { "\(isPad ? "iPadOS" : "iOS") \(version)" }

    /// Compared number by number (17.10 comes after 17.4). A version that can't be read isn't before anything.
    func isBefore(_ major: Int, _ minor: Int = 0) -> Bool {
        let numbers = version.split(separator: ".").prefix(2).map { Int($0) }
        guard let first = numbers.first, let mine = first else { return false }
        return (mine, (numbers.count > 1 ? numbers[1] : nil) ?? 0) < (major, minor)
    }

    /// Why touch control can't work, to follow "Control problem:"; nil when it can. The tunnel it goes through (the
    /// CoreDeviceProxy service) came with iOS 17.4.
    var controlProblem: String? {
        isBefore(17, 4) ? "touch control needs \(isPad ? "iPadOS" : "iOS") 17.4 or later, and this \(device) has \(name)" : nil
    }

    /// Why there can't be a picture over Wi-Fi; nil when there can. Before iOS 27 the device agrees to send its screen
    /// this way and then never sends a frame.
    var wifiProblem: String? {
        isBefore(27) ? "Mirroring over Wi-Fi needs \(isPad ? "iPadOS" : "iOS") 27 or later, and this \(device) has \(name). \(overCable)" : nil
    }

    /// What the cable can do for a device that's too old for Wi-Fi.
    private var overCable: String {
        controlProblem == nil ? "The cable works with it." : "Over the cable you can see its screen, but not control it."
    }
}
