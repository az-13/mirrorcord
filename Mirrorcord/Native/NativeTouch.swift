import Foundation

/// One iPhone reached without any helper, over USB or Wi-Fi: lockdown, the in-process CoreDevice tunnel, and service
/// discovery.
final class NativeDevice {
    let lockdown: Lockdown
    let tunnel: UserTunnel
    private(set) var discovery: ServiceDiscovery
    /// Over Wi-Fi only: keeps the tunnel open.
    private let heartbeat: Heartbeat?

    var isWiFi: Bool { lockdown.link.isWiFi }

    /// Times of each step, for logging (seconds).
    private(set) var timings: [(String, Double)] = []

    /// The iPhone on USB with this UDID (or the only one).
    /// `revealDeveloperMode`: when Developer Mode is off, make its switch appear in Settings before failing.
    convenience init(udid: String? = nil, revealDeveloperMode: Bool = false) throws {
        let started = Date()
        let usb = try USBMux.listDevices().filter { $0.connectionType == "USB" }
        let wanted = udid.map(RemoteControl.normalize)
        guard let device = usb.first(where: { wanted == nil || RemoteControl.normalize($0.udid) == wanted }) else {
            throw NativeError("no iPhone on USB: plug it in and unlock it")
        }
        try self.init(lockdown: try Lockdown(device: device), revealDeveloperMode: revealDeveloperMode,
                      lockdownSeconds: Date().timeIntervalSince(started))
    }

    /// From a lockdown connection already open, over USB or Wi-Fi. Closes it if anything fails.
    init(lockdown: Lockdown, revealDeveloperMode: Bool = false, lockdownSeconds: Double = 0) throws {
        var t = Date()
        var steps: [(String, Double)] = [("lockdown", lockdownSeconds)]
        func mark(_ step: String) { steps.append((step, Date().timeIntervalSince(t))); t = Date() }
        self.lockdown = lockdown
        if let problem = (try? lockdown.system())?.controlProblem {
            lockdown.close()
            throw NativeError("TOOOLD \(problem)")
        }
        if (try? lockdown.developerModeEnabled()) == false {
            if revealDeveloperMode { try? lockdown.revealDeveloperModeSwitch() }
            lockdown.close()
            throw NativeError("DEVMODE Developer Mode is off on the iPhone")
        }
        var heartbeat: Heartbeat?
        do {
            if lockdown.link.isWiFi {
                heartbeat = try Heartbeat(lockdown: lockdown)
                mark("heartbeat")
            }
            tunnel = try UserTunnel(lockdown: lockdown)
            mark("tunnel")
        } catch {
            heartbeat?.close()
            lockdown.close()
            throw error
        }
        self.heartbeat = heartbeat
        do {
            discovery = try ServiceDiscovery(tunnel: tunnel)
        } catch {
            tunnel.close(); heartbeat?.close(); lockdown.close()
            throw error
        }
        mark("services")
        timings = steps
    }

    func close() {
        discovery.close()
        tunnel.close()
        heartbeat?.close()
        lockdown.close()
    }

    /// Asks for the service list again on the same tunnel, after the developer disk image was loaded (its services
    /// are listed only to a new handshake).
    func rediscover() throws {
        let fresh = try ServiceDiscovery(tunnel: tunnel)
        let old = discovery
        discovery = fresh
        old.close()
    }

    func has(_ service: String) -> Bool { discovery.services[service] != nil }

    func open(_ service: String) throws -> RemoteXPCConnection {
        guard let port = discovery.services[service] else {
            throw NativeError("the iPhone doesn't offer \(service) (is the developer disk image mounted?)")
        }
        return try RemoteXPCConnection(stream: try tunnel.connect(port: port))
    }
}

/// Touches and hardware buttons through `dtuhidd`'s Indigo service (shipped in the developer disk image).
/// The device sends no replies: success only means the message went out.
final class IndigoHID {
    static let serviceName = "com.apple.coredevice.hid.indigo"

    enum Phase: UInt64 { case down = 0, move = 1, up = 2 }

    /// (usage page, usage) on the HID Consumer page, as Xcode sends them.
    static let buttons: [String: (page: UInt64, code: UInt64)] = [
        "home": (0x0C, 0x40), "lock": (0x0C, 0x30), "volumeUp": (0x0C, 0xE9), "volumeDown": (0x0C, 0xEA),
    ]

    private let connection: RemoteXPCConnection

    init(device: NativeDevice) throws {
        connection = try device.open(Self.serviceName)
    }

    var isOpen: Bool { connection.isOpen }

    /// `x`, `y`: 0...1 on the panel in its native portrait orientation. `second`: a second finger, for pinches
    /// (CoreDevice's digitizer event carries `pointOne` and an optional `pointTwo`).
    func touch(_ phase: Phase, x: Double, y: Double, second: (x: Double, y: Double)? = nil,
               edge: UInt64 = 0) throws {
        func point(_ x: Double, _ y: Double) -> XPC {
            .dict([("x", .double(min(max(x, 0), 1))), ("y", .double(min(max(y, 0), 1)))])
        }
        var payload: [(String, XPC)] = [("pointOne", point(x, y))]
        if let second { payload.append(("pointTwo", point(second.x, second.y))) }
        try connection.send(.dict([
            ("messageType", .string("IndigoDigitizerEvent")),
            ("payload", .dict(payload + [
                ("eventType", .uint64(phase.rawValue)),
                ("edge", .uint64(edge)),
                ("target", .uint64(0)),   // the main screen
            ])),
            ("featureIdentifier", .string("com.apple.coredevice.feature.remote.hid.digitizer")),
        ]))
    }

    func button(_ name: String, down: Bool) throws {
        guard let b = Self.buttons[name] else { throw NativeError("unknown button \(name)") }
        try connection.send(.dict([
            ("messageType", .string("IndigoButtonEvent")),
            ("payload", .dict([
                ("state", .uint64(down ? 1 : 2)),
                ("usagePage", .uint64(b.page)),
                ("usageCode", .uint64(b.code)),
            ])),
            ("featureIdentifier", .string("com.apple.coredevice.feature.remote.hid.button")),
        ]))
    }

    /// dtuhidd handles messages asynchronously: closing at once can drop the last one, so wait a moment first.
    func close() {
        Thread.sleep(forTimeInterval: 0.1)
        connection.close()
    }
}

/// CoreDevice services (deviceinfo and friends) take one request envelope and answer with `CoreDevice.output`.
enum CoreDevice {
    static func invoke(_ connection: RemoteXPCConnection, feature: String, action: String? = nil, input: XPC = .dict([]),
                       timeout: TimeInterval = 10) throws -> XPC {
        var request: [(String, XPC)] = [
            ("CoreDevice.CoreDeviceDDIProtocolVersion", .int64(2)),
            ("CoreDevice.coreDeviceVersion", .dict([
                ("components", .array([.uint64(629), .uint64(3)])),
                ("originalComponentsCount", .int64(2)),
                ("stringValue", .string("629.3")),
            ])),
            ("CoreDevice.deviceIdentifier", .string(UUID().uuidString)),
            ("CoreDevice.input", input),
            ("CoreDevice.invocationIdentifier", .string(UUID().uuidString)),
            ("CoreDevice.featureIdentifier", .string(feature)),
            ("CoreDevice.action", .dict([])),
        ]
        if let action { request.append(("CoreDevice.actionIdentifier", .string(action))) }
        let reply = try connection.request(.dict(request), timeout: timeout)
        guard let output = reply["CoreDevice.output"] else {
            let detail = reply["CoreDevice.error"]?["userInfo"]?["NSLocalizedDescription"]?.string
            throw NativeError("\(feature) failed: \(detail ?? reply.description.prefix(200).description)")
        }
        return output
    }

    /// The touch-panel rotation: the display's current orientation composed with the panel's
    /// nativeOrientation. Many iPads report nativeOrientation rot270 (their touch panel is turned from the
    /// UI), so using currentOrientation alone sends every touch rotated by 90 degrees.
    static func orientation(_ device: NativeDevice) throws -> String {
        let connection = try device.open("com.apple.coredevice.deviceinfo")
        defer { connection.close() }
        let output = try invoke(connection, feature: "com.apple.coredevice.feature.getdisplayinfo")
        guard case .array(let displays)? = output["displays"] else { throw NativeError("the iPhone listed no displays") }
        let main = displays.first(where: { $0["displayId"]?.uint == 1 }) ?? displays.first
        let current = main?["currentOrientation"]?.string ?? "rot0"
        let native = main?["nativeOrientation"]?.string ?? "rot0"
        let degrees = ["rot90": 90, "rot180": 180, "rot270": 270]
        let total = ((degrees[current] ?? 0) + (degrees[native] ?? 0)) % 360
        switch total {
        case 90: return "rot90"
        case 180: return "rot180"
        case 270: return "rot270"
        default: return "rot0"
        }
    }
}

/// The iPhone's clipboard (`pasteboardservice`): plain XPC commands, no CoreDevice envelope.
final class Pasteboard {
    private let connection: RemoteXPCConnection

    init(device: NativeDevice) throws {
        connection = try device.open("com.apple.coredevice.pasteboardservice")
    }

    var isOpen: Bool { connection.isOpen }

    func setText(_ text: String) throws {
        let types = ["public.utf8-plain-text", "public.plain-text", "public.text"]
        let bytes = Data(text.utf8)
        _ = try connection.request(.dict([
            ("command", .string("SET")),
            ("pasteboardName", .string("general")),
            ("items", .array([.dict([
                ("types", .array(types.map { .string($0) })),
                ("data", .dict(types.map { ($0, .dict([("data", .data(bytes))])) })),
            ])])),
            ("sourceMetadata", .null),
        ]))
    }

    func close() { connection.close() }
}

extension Lockdown {
    /// iOS hides the Developer Mode switch until a developer tool asks for it; this makes it appear in
    /// Settings > Privacy & Security. It does not turn Developer Mode on.
    func revealDeveloperModeSwitch() throws {
        let service = try connect(try startService("com.apple.amfi.lockdown"), readTimeout: 10)
        defer { service.close() }
        try Lockdown.sendPlist(["action": 0], on: service)
        let reply = try Lockdown.receivePlist(from: service)
        if let error = reply["Error"] as? String { throw NativeError("couldn't show the Developer Mode switch: \(error)") }
    }
}
