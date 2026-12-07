import Foundation

/// One USB iPhone reached without any helper: lockdown, the in-process CoreDevice tunnel, and service discovery.
final class NativeDevice {
    let lockdown: Lockdown
    let tunnel: UserTunnel
    let discovery: ServiceDiscovery

    /// Times of each step, for logging (seconds).
    private(set) var timings: [(String, Double)] = []

    init(udid: String? = nil) throws {
        var t = Date()
        var steps: [(String, Double)] = []
        func mark(_ step: String) { steps.append((step, Date().timeIntervalSince(t))); t = Date() }

        let usb = try USBMux.listDevices().filter { $0.connectionType == "USB" }
        let normalized = udid.map { $0.replacingOccurrences(of: "-", with: "").lowercased() }
        guard let device = usb.first(where: { $0.udid.replacingOccurrences(of: "-", with: "").lowercased() == normalized })
                ?? usb.first else {
            throw NativeError("no iPhone on USB: plug it in and unlock it")
        }
        lockdown = try Lockdown(device: device)
        mark("lockdown")
        if lockdown.developerModeEnabled() == false {
            throw NativeError("Developer Mode is off on the iPhone")
        }
        tunnel = try UserTunnel(lockdown: lockdown)
        mark("tunnel")
        discovery = try ServiceDiscovery(tunnel: tunnel)
        mark("services")
        timings = steps
    }

    func close() {
        discovery.close()
        tunnel.close()
        lockdown.close()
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

    /// `x`, `y`: 0...1 on the panel in its native portrait orientation.
    func touch(_ phase: Phase, x: Double, y: Double) throws {
        try connection.send(.dict([
            ("messageType", .string("IndigoDigitizerEvent")),
            ("payload", .dict([
                ("pointOne", .dict([("x", .double(min(max(x, 0), 1))), ("y", .double(min(max(y, 0), 1)))])),
                ("eventType", .uint64(phase.rawValue)),
                ("edge", .uint64(0)),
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
