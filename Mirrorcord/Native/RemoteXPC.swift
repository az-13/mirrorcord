import CryptoKit
import Foundation

/// RemoteXPC: XPC messages carried in HTTP/2 DATA frames. Stream 1 carries requests, stream 3 replies; headers are
/// always empty, so no HPACK is needed. A reader thread handles flow control (WINDOW_UPDATE, SETTINGS, PING) and
/// queues replies.
final class RemoteXPCConnection {
    private static let preface = Data("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n".utf8)
    private static let rootChannel: UInt32 = 1
    private static let replyChannel: UInt32 = 3
    private static let ourWindow: UInt32 = 16 * 1024 * 1024

    enum FrameType: UInt8 { case data = 0, headers = 1, rstStream = 3, settings = 4, ping = 6, goAway = 7, windowUpdate = 8 }

    let stream: ByteStream
    private let writeLock = NSLock()
    private let cond = NSCondition()
    private var nextMessageID: UInt64 = 0
    private var connectionWindow = 65535
    private var peerInitialWindow = 65535
    private var streamWindows: [UInt32: Int] = [:]
    private var peerMaxFrame = 16384
    private var replies: [XPC] = []
    private var buffers: [UInt32: Data] = [:]
    private var receivedSettings = false
    private var failure: NativeError?
    private var consumed = 0
    private var nextStreamID: UInt32 = 5          // streams we open for files: odd, after 1 and 3
    private var fileStreams: Set<UInt32> = []
    private var resetFileStreams: Set<UInt32> = []

    init(stream: ByteStream) throws {
        self.stream = stream
        try stream.write(Self.preface)
        try sendFrame(.settings, flags: 0, stream: 0,
                      payload: Self.setting(3, 100) + Self.setting(4, Self.ourWindow))
        try sendFrame(.windowUpdate, flags: 0, stream: 0, payload: Self.u32(Self.ourWindow - 65535))
        try sendFrame(.headers, flags: 0x4, stream: Self.rootChannel, payload: Data())
        // The order matters to the device (it checks it): request #0 on stream 1, headers on 3, then the two
        // handshake markers.
        try send(.dict([]))
        try sendFrame(.headers, flags: 0x4, stream: Self.replyChannel, payload: Data())
        try sendData(stream: Self.rootChannel,
                     XPCWrapper(flags: XPCWrapper.Flags(rawValue: 0x0201), messageID: 0, payload: nil).encoded())
        try sendData(stream: Self.replyChannel,
                     XPCWrapper(flags: [.alwaysSet, .initHandshake], messageID: 0, payload: nil).encoded())

        let thread = Thread { [weak self] in self?.readLoop() }
        thread.name = "Mirrorcord RemoteXPC"
        thread.qualityOfService = .userInteractive
        thread.start()

        cond.lock()
        let deadline = Date().addingTimeInterval(5)
        while !receivedSettings && failure == nil && cond.wait(until: deadline) {}
        let ok = receivedSettings, why = failure
        cond.unlock()
        guard ok else {
            stream.close()
            throw NativeError("RemoteXPC handshake: \(why?.message ?? "no answer")", stalled: why?.stalled ?? true)
        }
    }

    func close() { stream.close() }

    /// False once the device reset or closed the connection.
    var isOpen: Bool {
        cond.lock(); defer { cond.unlock() }
        return failure == nil && (stream as? TCPConnection)?.isOpen ?? true
    }

    /// Sends one XPC dictionary on the request stream.
    func send(_ message: XPC, wantingReply: Bool = false) throws {
        cond.lock()
        let id = nextMessageID
        // Each side numbers its own messages with its own parity: ours are odd (only the empty first one is 0).
        nextMessageID = (nextMessageID + 1) | 1
        cond.unlock()
        var flags: XPCWrapper.Flags = [.alwaysSet]
        if !message.entries.isEmpty { flags.insert(.dataPresent) }
        if wantingReply { flags.insert(.wantingReply) }
        try sendData(stream: Self.rootChannel, XPCWrapper(flags: flags, messageID: id, payload: message).encoded())
    }

    /// Sends the bytes of a file a message announced with `.fileTransfer(id:size:)`, on a stream of its own. The
    /// stream's first frame carries the transfer id, which is how the device matches it to the announcement; the
    /// bytes follow at once (waiting for the device's acknowledgement makes it reset the stream).
    func sendFile(transferID: UInt64, _ bytes: Data) throws {
        cond.lock()
        let id = nextStreamID
        nextStreamID += 2
        fileStreams.insert(id)
        cond.unlock()
        try sendFrame(.headers, flags: 0x4, stream: id, payload: Data())
        try sendData(stream: id, XPCWrapper(flags: [.alwaysSet, .fileTxStreamRequest], messageID: transferID, payload: nil).encoded())
        try sendData(stream: id, bytes)
        try sendFrame(.data, flags: 0x1, stream: id, payload: Data())   // END_STREAM
    }

    /// DATA frames as the peer's windows allow. Every one counts against them, the handshake's included: a frame left
    /// uncounted lets a later large send overrun the window, which the device answers with GOAWAY.
    private func sendData(stream id: UInt32, _ bytes: Data) throws {
        var offset = 0
        while offset < bytes.count {
            let chunk = try reserve(stream: id, wanted: bytes.count - offset)
            try sendFrame(.data, flags: 0, stream: id,
                          payload: bytes.subdata(in: bytes.startIndex + offset ..< bytes.startIndex + offset + chunk))
            offset += chunk
        }
    }

    /// The next non-empty dictionary the device sends.
    func receive(timeout: TimeInterval = 10) throws -> XPC {
        cond.lock()
        defer { cond.unlock() }
        let deadline = Date().addingTimeInterval(timeout)
        while replies.isEmpty && failure == nil {
            if !cond.wait(until: deadline) { throw NativeError("RemoteXPC: no reply in time", stalled: true) }
        }
        if !replies.isEmpty { return replies.removeFirst() }
        throw NativeError("RemoteXPC: \(failure?.message ?? "closed")", stalled: failure?.stalled ?? false)
    }

    func request(_ message: XPC, timeout: TimeInterval = 10) throws -> XPC {
        try send(message, wantingReply: true)
        return try receive(timeout: timeout)
    }

    // MARK: Frames

    private func reserve(stream id: UInt32, wanted: Int) throws -> Int {
        cond.lock()
        defer { cond.unlock() }
        while true {
            if let failure { throw NativeError("RemoteXPC: \(failure)", stalled: failure.stalled) }
            if resetFileStreams.contains(id) { throw NativeError("RemoteXPC: the device refused the file") }
            let budget = min(connectionWindow, streamWindows[id] ?? peerInitialWindow, peerMaxFrame, wanted)
            if budget > 0 {
                connectionWindow -= budget
                streamWindows[id] = (streamWindows[id] ?? peerInitialWindow) - budget
                return budget
            }
            if !cond.wait(until: Date().addingTimeInterval(30)) {
                failure = NativeError("the device stopped reading", stalled: true)   // the rest of this message can't follow later
                cond.broadcast()
            }
        }
    }

    private func sendFrame(_ type: FrameType, flags: UInt8, stream id: UInt32, payload: Data) throws {
        var header = Data([UInt8(payload.count >> 16 & 0xFF), UInt8(payload.count >> 8 & 0xFF), UInt8(payload.count & 0xFF),
                           type.rawValue, flags])
        header.append(Self.u32(id & 0x7FFF_FFFF))
        writeLock.lock(); defer { writeLock.unlock() }
        try stream.write(header + payload)
    }

    private func readLoop() {
        do {
            while true {
                let header = try stream.readExactly(9)
                let b = [UInt8](header)
                let length = Int(b[0]) << 16 | Int(b[1]) << 8 | Int(b[2])
                let type = b[3], flags = b[4]
                let id = (UInt32(b[5]) << 24 | UInt32(b[6]) << 16 | UInt32(b[7]) << 8 | UInt32(b[8])) & 0x7FFF_FFFF
                let payload = length > 0 ? try stream.readExactly(length) : Data()
                try handleFrame(type: type, flags: flags, stream: id, payload: payload)
            }
        } catch {
            cond.lock(); if failure == nil { failure = error as? NativeError ?? NativeError("\(error)") }; cond.broadcast(); cond.unlock()
        }
    }

    private func handleFrame(type: UInt8, flags: UInt8, stream id: UInt32, payload: Data) throws {
        let p = [UInt8](payload)
        switch FrameType(rawValue: type) {
        case .settings:
            guard flags & 0x1 == 0 else { return }   // an ACK of ours
            cond.lock()
            var i = 0
            while i + 6 <= p.count {
                let key = Int(p[i]) << 8 | Int(p[i + 1])
                let value = Int(p[i + 2]) << 24 | Int(p[i + 3]) << 16 | Int(p[i + 4]) << 8 | Int(p[i + 5])
                if key == 4 {
                    let delta = value - peerInitialWindow
                    peerInitialWindow = value
                    for (k, v) in streamWindows { streamWindows[k] = v + delta }
                }
                if key == 5 { peerMaxFrame = value }
                i += 6
            }
            receivedSettings = true
            cond.broadcast(); cond.unlock()
            try sendFrame(.settings, flags: 0x1, stream: 0, payload: Data())
        case .windowUpdate:
            guard p.count >= 4 else { return }
            let increment = (Int(p[0]) << 24 | Int(p[1]) << 16 | Int(p[2]) << 8 | Int(p[3])) & 0x7FFF_FFFF
            cond.lock()
            if id == 0 { connectionWindow += increment } else { streamWindows[id] = (streamWindows[id] ?? peerInitialWindow) + increment }
            cond.broadcast(); cond.unlock()
        case .ping:
            if flags & 0x1 == 0 { try sendFrame(.ping, flags: 0x1, stream: 0, payload: payload) }
        case .goAway:
            let reason = p.count > 8 ? String(decoding: p[8...], as: UTF8.self) : ""
            cond.lock(); failure = NativeError("the device closed the connection \(reason)"); cond.broadcast(); cond.unlock()
        case .rstStream:
            cond.lock()
            // A file stream is reset once the device has what it wanted from it; only the message streams matter.
            if fileStreams.contains(id) { resetFileStreams.insert(id) } else { failure = NativeError("the device reset stream \(id)") }
            cond.broadcast(); cond.unlock()
        case .data:
            cond.lock()
            var buffer = (buffers[id] ?? Data()) + payload
            while let (message, used) = try XPCWrapper.parse(buffer) {
                buffer = buffer.subdata(in: used..<buffer.count)
                if let body = message.payload, !body.entries.isEmpty { replies.append(body) }
            }
            buffers[id] = buffer
            consumed += payload.count
            let refill = consumed >= 1 << 20 ? consumed : 0
            if refill > 0 { consumed = 0 }
            cond.broadcast(); cond.unlock()
            if refill > 0 {   // keep the device's view of our windows topped up
                try sendFrame(.windowUpdate, flags: 0, stream: 0, payload: Self.u32(UInt32(refill)))
                try sendFrame(.windowUpdate, flags: 0, stream: id, payload: Self.u32(UInt32(refill)))
            }
        default:
            break
        }
    }

    private static func u32(_ v: UInt32) -> Data { Data([UInt8(v >> 24), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)]) }
    private static func setting(_ key: UInt16, _ value: UInt32) -> Data { Data([UInt8(key >> 8), UInt8(key & 0xFF)]) + u32(value) }
}

/// RemoteServiceDiscovery: the device's list of services and their ports inside the tunnel.
final class ServiceDiscovery {
    let connection: RemoteXPCConnection
    let services: [String: UInt16]
    let properties: XPC
    private let entries: [String: XPC]

    init(tunnel: UserTunnel) throws {
        connection = try RemoteXPCConnection(stream: try tunnel.connect(port: tunnel.rsdPort))
        try connection.send(.dict([
            ("MessageType", .string("Handshake")),
            ("MessagingProtocolVersion", .uint64(7)),
            ("UUID", .uuid(Self.hostUUID())),
            ("Properties", .dict([
                ("RemoteXPCVersionFlags", .uint64(0x0100_0000_0000_0006)),
                ("SensitivePropertiesVisible", .bool(true)),
            ])),
            ("Services", .dict([])),
        ]))
        let info = try connection.receive()
        var services: [String: UInt16] = [:]
        var entries: [String: XPC] = [:]
        for (name, entry) in info["Services"]?.entries ?? [] {
            if let port = entry["Port"]?.uint { services[name] = UInt16(port) }
            entries[name] = entry
        }
        guard !services.isEmpty else { throw NativeError("service discovery: the iPhone listed no services") }
        self.services = services
        self.entries = entries
        properties = info["Properties"] ?? .null
    }

    func close() { connection.close() }

    /// The capabilities a service advertises, if it lists any.
    func features(of service: String) -> [String] {
        guard case .array(let items)? = entries[service]?["Properties"]?["Features"] else { return [] }
        return items.compactMap(\.string)
    }

    /// Every connection to one tunnel must present the same UUID (the device re-attaches otherwise), so it is derived
    /// from the host name: a version-3 UUID in the DNS namespace, the same value pymobiledevice3 uses.
    static func hostUUID() -> UUID {
        var name = [CChar](repeating: 0, count: 256)
        gethostname(&name, name.count)
        let namespace = UUID(uuidString: "6ba7b810-9dad-11d1-80b4-00c04fd430c8")!
        var input = withUnsafeBytes(of: namespace.uuid) { Data($0) }
        input.append(Data(String(cString: name).utf8))
        var b = Array(Insecure.MD5.hash(data: input))
        b[6] = b[6] & 0x0F | 0x30
        b[8] = b[8] & 0x3F | 0x80
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }
}
