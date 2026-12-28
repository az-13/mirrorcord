import Foundation
import QuartzCore

/// The iPhone's CoreDevice tunnel, over USB or Wi-Fi, run entirely inside this process.
///
/// lockdown starts `CoreDeviceProxy`; after a short JSON handshake that connection carries raw IPv6 packets between a
/// private address for this Mac and one for the phone. A kernel tunnel interface would need root, so the TCP that rides
/// on those packets is done here instead. The link underneath is itself TCP (over USB or Wi-Fi: lossless and in order),
/// so this TCP is deliberately small: no reordering, no congestion control, and a plain timer for the rare resend.
/// UDP is here too, for the Wi-Fi picture: the phone sends its video as RTP to a port in this process.
final class UserTunnel {
    static let serviceName = "com.apple.internal.devicecompute.CoreDeviceProxy"

    let localAddress: [UInt8]
    let serverAddress: [UInt8]
    let serverAddressText: String
    let localAddressText: String
    let rsdPort: UInt16
    let mtu: Int

    private let stream: ByteStream
    private let writeLock = NSLock()
    private let lock = NSLock()
    private var connections: [UInt16: TCPConnection] = [:]
    /// UDP ports open in this process: datagrams for them go to the handler, on the tunnel's reader thread.
    private var udpHandlers: [UInt16: (Data, UInt16) -> Void] = [:]
    /// A segment not acknowledged for this long is sent again. Wi-Fi can hold packets for most of a second.
    let resendAfter: TimeInterval
    /// When the phone last sent anything: the Wi-Fi picture's watchdog reads it.
    private(set) var lastReceived = CACurrentMediaTime()
    private var closed = false
    private var timer: DispatchSourceTimer?
    private(set) var closeReason: String?
    private var closedByStall = false
    /// Set when a packet couldn't be sent: part of it may have gone, so nothing can follow it. Under `writeLock`.
    private var writeError: Error?
    private var closeHandlers: [(String) -> Void] = []
    var isClosed: Bool { lock.lock(); defer { lock.unlock() }; return closed }
    /// Called once, on a background thread, when the tunnel goes down (the phone was unplugged, for example).
    /// Each handler added is called; one added after the tunnel went down is called at once.
    func onClose(_ handler: @escaping (String) -> Void) {
        lock.lock()
        let already = closed
        if !already { closeHandlers.append(handler) }
        lock.unlock()
        if already { handler(closeReason ?? "the tunnel closed") }
    }

    init(lockdown: Lockdown) throws {
        resendAfter = lockdown.link.isWiFi ? 1.0 : 0.5
        let stream = try lockdown.connect(try lockdown.startService(Self.serviceName), readTimeout: 30)
        self.stream = stream
        let request = try JSONSerialization.data(withJSONObject: ["type": "clientHandshakeRequest", "mtu": 16000])
        var length = UInt16(request.count).bigEndian
        try stream.write(Data("CDTunnel".utf8) + Data(bytes: &length, count: 2) + request)
        let header = try stream.readExactly(10)
        guard header.prefix(8) == Data("CDTunnel".utf8) else { throw NativeError("tunnel: unexpected handshake reply") }
        let bodyLength = Int(header[header.startIndex + 8]) << 8 | Int(header[header.startIndex + 9])
        let body = try stream.readExactly(bodyLength)
        guard let reply = try JSONSerialization.jsonObject(with: body) as? [String: Any],
              let client = reply["clientParameters"] as? [String: Any],
              let local = client["address"] as? String, let server = reply["serverAddress"] as? String,
              let localBytes = Self.ipv6(local), let serverBytes = Self.ipv6(server) else {
            throw NativeError("tunnel: handshake reply is missing addresses")
        }
        localAddress = localBytes
        serverAddress = serverBytes
        serverAddressText = server
        localAddressText = local
        rsdPort = UInt16(reply["serverRSDPort"] as? Int ?? 58783)
        mtu = client["mtu"] as? Int ?? 1280
        stream.setReadTimeout(nil)   // from here on it may well be quiet

        let thread = Thread { [weak self] in self?.readLoop() }
        thread.name = "Mirrorcord tunnel"
        thread.qualityOfService = .userInteractive
        thread.start()

        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
        timer.schedule(deadline: .now() + 0.25, repeating: 0.25)
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        self.timer = timer
    }

    deinit { close() }

    func close() {
        lock.lock()
        let wasClosed = closed
        closed = true
        let all = Array(connections.values)
        connections.removeAll()
        let handlers = closeHandlers
        closeHandlers = []
        let stalled = closedByStall
        lock.unlock()
        guard !wasClosed else { return }
        timer?.cancel()
        stream.close()
        for c in all { c.fail(stalled ? .stoppedResponding : NativeError("the tunnel closed")) }
        for handler in handlers { handler(closeReason ?? "the tunnel closed") }
    }

    /// Opens a TCP connection to `port` on the phone and waits for it to be established.
    func connect(port: UInt16, timeout: TimeInterval = 5) throws -> TCPConnection {
        lock.lock()
        guard !closed else {
            let stalled = closedByStall
            lock.unlock()
            throw NativeError("the tunnel is closed", stalled: stalled)
        }
        var localPort = UInt16.random(in: 49152...65000)
        while connections[localPort] != nil { localPort = UInt16.random(in: 49152...65000) }
        let connection = TCPConnection(tunnel: self, localPort: localPort, remotePort: port, mss: max(536, mtu - 60),
                                       resendAfter: resendAfter)
        connections[localPort] = connection
        lock.unlock()
        do {
            try connection.open(timeout: timeout)
        } catch {
            remove(connection)
            throw error
        }
        return connection
    }

    func remove(_ connection: TCPConnection) {
        lock.lock(); connections.removeValue(forKey: connection.localPort); lock.unlock()
    }

    // MARK: UDP

    /// Opens a UDP port in this process; `handler` gets each datagram and the phone's source port, on the tunnel's
    /// reader thread (keep it quick: everything else waits behind it).
    func openUDP(_ handler: @escaping (Data, UInt16) -> Void) -> UInt16 {
        lock.lock(); defer { lock.unlock() }
        var port = UInt16.random(in: 50000...60000)
        while udpHandlers[port] != nil || connections[port] != nil { port = UInt16.random(in: 50000...60000) }
        udpHandlers[port] = handler
        return port
    }

    func closeUDP(_ port: UInt16) {
        lock.lock(); udpHandlers.removeValue(forKey: port); lock.unlock()
    }

    func sendUDP(from sourcePort: UInt16, to destinationPort: UInt16, _ payload: Data) throws {
        try sendPacket(UDPDatagram.packet(from: localAddress, to: serverAddress, sourcePort: sourcePort,
                                          destinationPort: destinationPort, payload: payload))
    }

    func sendPacket(_ packet: Data) throws {
        writeLock.lock(); defer { writeLock.unlock() }
        if let writeError { throw writeError }
        do { try stream.write(packet) } catch {
            writeError = error
            lost(error)
            // Not from here: whoever sends may hold a connection's lock, and closing needs those.
            DispatchQueue.global(qos: .userInitiated).async { [self] in close() }
            throw error
        }
    }

    /// Remembers why the tunnel goes down: the first reason is the real one.
    private func lost(_ error: Error) {
        lock.lock(); defer { lock.unlock() }
        guard closeReason == nil, !closed else { return }
        closeReason = "\(error)"
        closedByStall = (error as? NativeError)?.stalled ?? false
    }

    private func tick() {
        lock.lock(); let all = Array(connections.values); lock.unlock()
        for c in all { c.retransmitIfNeeded() }
    }

    private func readLoop() {
        do {
            while true {
                let header = try stream.readExactly(40)
                let length = Int(header[header.startIndex + 4]) << 8 | Int(header[header.startIndex + 5])
                let payload = length > 0 ? try stream.readExactly(length) : Data()
                lastReceived = CACurrentMediaTime()
                let next = header[header.startIndex + 6]
                if next == 17 {   // UDP: the Wi-Fi picture
                    guard payload.count >= 8 else { continue }
                    let base = payload.startIndex
                    let source = UInt16(payload[base]) << 8 | UInt16(payload[base + 1])
                    let destination = UInt16(payload[base + 2]) << 8 | UInt16(payload[base + 3])
                    let udpLength = min(Int(payload[base + 4]) << 8 | Int(payload[base + 5]), payload.count)
                    lock.lock(); let handler = udpHandlers[destination]; lock.unlock()
                    if let handler, udpLength >= 8 { handler(payload.subdata(in: base + 8 ..< base + udpLength), source) }
                    continue
                }
                guard next == 6 else { continue }
                guard let segment = TCPSegment(payload) else { continue }
                lock.lock(); let connection = connections[segment.destinationPort]; lock.unlock()
                connection?.handle(segment)
            }
        } catch {
            lost(error)
        }
        close()
    }

    static func ipv6(_ text: String) -> [UInt8]? {
        var address = in6_addr()
        guard inet_pton(AF_INET6, text, &address) == 1 else { return nil }
        return withUnsafeBytes(of: &address) { Array($0) }
    }
}

/// IPv6 + UDP, checksum included (it is mandatory over IPv6).
enum UDPDatagram {
    static func packet(from source: [UInt8], to destination: [UInt8], sourcePort: UInt16, destinationPort: UInt16,
                       payload: Data) -> Data {
        let length = 8 + payload.count
        var udp: [UInt8] = [UInt8(sourcePort >> 8), UInt8(sourcePort & 0xFF), UInt8(destinationPort >> 8),
                            UInt8(destinationPort & 0xFF), UInt8(length >> 8), UInt8(length & 0xFF), 0, 0]
        udp += payload
        var sum: UInt32 = 0
        func add(_ bytes: [UInt8]) {
            var i = 0
            while i + 1 < bytes.count { sum &+= UInt32(bytes[i]) << 8 | UInt32(bytes[i + 1]); i += 2 }
            if i < bytes.count { sum &+= UInt32(bytes[i]) << 8 }
        }
        add(source); add(destination)
        add([0, 0, UInt8(length >> 8), UInt8(length & 0xFF), 0, 0, 0, 17])
        add(udp)
        while sum >> 16 != 0 { sum = (sum & 0xFFFF) + (sum >> 16) }
        var checksum = ~UInt16(sum)
        if checksum == 0 { checksum = 0xFFFF }
        udp[6] = UInt8(checksum >> 8); udp[7] = UInt8(checksum & 0xFF)
        let ip: [UInt8] = [0x60, 0, 0, 0, UInt8(length >> 8), UInt8(length & 0xFF), 17, 64]
        return Data(ip + source + destination + udp)
    }
}

struct TCPSegment {
    static let fin: UInt8 = 0x01, syn: UInt8 = 0x02, rst: UInt8 = 0x04, psh: UInt8 = 0x08, ack: UInt8 = 0x10

    let sourcePort: UInt16
    let destinationPort: UInt16
    let seq: UInt32
    let ackNumber: UInt32
    let flags: UInt8
    let window: UInt16
    let payload: Data

    init?(_ data: Data) {
        let b = [UInt8](data)
        guard b.count >= 20 else { return nil }
        func u16(_ i: Int) -> UInt16 { UInt16(b[i]) << 8 | UInt16(b[i + 1]) }
        func u32(_ i: Int) -> UInt32 { UInt32(b[i]) << 24 | UInt32(b[i + 1]) << 16 | UInt32(b[i + 2]) << 8 | UInt32(b[i + 3]) }
        let offset = Int(b[12] >> 4) * 4
        guard offset >= 20, offset <= b.count else { return nil }
        sourcePort = u16(0); destinationPort = u16(2); seq = u32(4); ackNumber = u32(8)
        flags = b[13]; window = u16(14)
        payload = Data(b[offset...])
    }

    /// An IPv6 packet carrying one TCP segment, checksum included.
    static func packet(from source: [UInt8], to destination: [UInt8], sourcePort: UInt16, destinationPort: UInt16,
                       seq: UInt32, ack: UInt32, flags: UInt8, window: UInt16, mss: UInt16? = nil, payload: Data = Data()) -> Data {
        var tcp = [UInt8]()
        func p16(_ v: UInt16) { tcp += [UInt8(v >> 8), UInt8(v & 0xFF)] }
        func p32(_ v: UInt32) { tcp += [UInt8(v >> 24), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }
        let headerLength = mss == nil ? 20 : 24
        p16(sourcePort); p16(destinationPort); p32(seq); p32(ack)
        tcp += [UInt8(headerLength / 4) << 4, flags]
        p16(window); p16(0); p16(0)   // checksum filled in below; no urgent pointer
        if let mss { tcp += [2, 4]; p16(mss) }
        tcp += payload

        let tcpLength = tcp.count
        var sum: UInt32 = 0
        func add(_ bytes: [UInt8]) {
            var i = 0
            while i + 1 < bytes.count { sum &+= UInt32(bytes[i]) << 8 | UInt32(bytes[i + 1]); i += 2 }
            if i < bytes.count { sum &+= UInt32(bytes[i]) << 8 }
        }
        add(source); add(destination)
        add([UInt8(tcpLength >> 24 & 0xFF), UInt8(tcpLength >> 16 & 0xFF), UInt8(tcpLength >> 8 & 0xFF), UInt8(tcpLength & 0xFF), 0, 0, 0, 6])
        add(tcp)
        while sum >> 16 != 0 { sum = (sum & 0xFFFF) + (sum >> 16) }
        let checksum = ~UInt16(sum)
        tcp[16] = UInt8(checksum >> 8); tcp[17] = UInt8(checksum & 0xFF)

        var ip: [UInt8] = [0x60, 0, 0, 0, UInt8(tcpLength >> 8), UInt8(tcpLength & 0xFF), 6, 64]
        ip += source + destination
        return Data(ip + tcp)
    }
}

/// One TCP connection inside the tunnel, used as a blocking byte stream.
final class TCPConnection: ByteStream {
    enum State { case synSent, established, closed }

    let localPort: UInt16
    let remotePort: UInt16
    private unowned let tunnel: UserTunnel
    private let mss: Int
    private let resendAfter: TimeInterval
    private let cond = NSCondition()
    private let sendLock = NSLock()
    private var state = State.synSent
    private var iss = UInt32.random(in: 0...UInt32.max)
    private var sndUna: UInt32 = 0
    private var sndNxt: UInt32 = 0
    private var sndWnd: UInt32 = 65535
    private var rcvNxt: UInt32 = 0
    private var unacked = Data()          // bytes from sndUna to sndNxt, for a resend
    private var lastProgress = Date()
    private var received = Data()
    private var peerFinished = false
    private var failure: NativeError?
    private static let window: UInt16 = 65535
    /// How long a write waits for the iPhone to take more data, in seconds.
    private static let writeTimeout: TimeInterval = 60

    init(tunnel: UserTunnel, localPort: UInt16, remotePort: UInt16, mss: Int, resendAfter: TimeInterval = 0.5) {
        self.tunnel = tunnel
        self.resendAfter = resendAfter
        self.localPort = localPort
        self.remotePort = remotePort
        self.mss = min(mss, 16000)
        sndUna = iss
        sndNxt = iss &+ 1
    }

    private func packet(seq: UInt32, flags: UInt8, mss: UInt16? = nil, payload: Data = Data()) -> Data {
        TCPSegment.packet(from: tunnel.localAddress, to: tunnel.serverAddress, sourcePort: localPort, destinationPort: remotePort,
                          seq: seq, ack: flags & TCPSegment.syn != 0 && flags & TCPSegment.ack == 0 ? 0 : rcvNxt,
                          flags: flags, window: Self.window, mss: mss, payload: payload)
    }

    func open(timeout: TimeInterval) throws {
        let deadline = Date().addingTimeInterval(timeout)
        cond.lock()
        defer { cond.unlock() }
        while state == .synSent && failure == nil {
            try? tunnel.sendPacket(packet(seq: iss, flags: TCPSegment.syn, mss: UInt16(mss)))
            let retry = min(deadline, Date().addingTimeInterval(1))
            while state == .synSent && failure == nil && cond.wait(until: retry) {}
            if Date() >= deadline { break }
        }
        if let failure { throw NativeError("tunnel connect to port \(remotePort): \(failure)", stalled: failure.stalled) }
        guard state == .established else { throw NativeError("tunnel connect to port \(remotePort) timed out", stalled: true) }
    }

    /// Called on the tunnel's reader thread.
    func handle(_ s: TCPSegment) {
        var reply: Data?
        cond.lock()
        defer {
            cond.broadcast()
            cond.unlock()
            if let reply { try? tunnel.sendPacket(reply) }
        }
        if s.flags & TCPSegment.rst != 0 {
            failure = NativeError(state == .synSent ? "refused" : "reset by the iPhone")
            state = .closed
            return
        }
        switch state {
        case .synSent:
            guard s.flags & TCPSegment.syn != 0, s.flags & TCPSegment.ack != 0, s.ackNumber == iss &+ 1 else { return }
            rcvNxt = s.seq &+ 1
            sndUna = s.ackNumber
            sndWnd = UInt32(s.window)
            state = .established
            lastProgress = Date()
            reply = packet(seq: sndNxt, flags: TCPSegment.ack)
        case .established:
            if s.flags & TCPSegment.ack != 0 {
                let advance = Int32(bitPattern: s.ackNumber &- sndUna)
                let outstanding = Int32(bitPattern: sndNxt &- sndUna)
                if advance > 0 && advance <= outstanding {
                    unacked.removeFirst(min(Int(advance), unacked.count))
                    sndUna = s.ackNumber
                    lastProgress = Date()
                }
                sndWnd = UInt32(s.window)
            }
            // A segment that isn't the next one we expect gets an ACK saying where we are. That is how TCP
            // keep-alive probes work (one byte before what we have, often empty): dtuhidd sends them every few
            // seconds on an idle connection and resets it if they go unanswered.
            var needAck = s.seq != rcvNxt
            if !s.payload.isEmpty {
                let offset = Int32(bitPattern: rcvNxt &- s.seq)   // bytes of this segment we already have
                if offset >= 0 && Int(offset) < s.payload.count {
                    received.append(s.payload.dropFirst(Int(offset)))
                    rcvNxt = s.seq &+ UInt32(s.payload.count)
                }
                needAck = true
            }
            if s.flags & TCPSegment.fin != 0 && s.seq &+ UInt32(s.payload.count) == rcvNxt {
                rcvNxt &+= 1
                peerFinished = true
                needAck = true
            }
            if needAck { reply = packet(seq: sndNxt, flags: TCPSegment.ack) }
        case .closed:
            break
        }
    }

    func retransmitIfNeeded() {
        cond.lock()
        guard state == .established, !unacked.isEmpty, Date().timeIntervalSince(lastProgress) > resendAfter else { cond.unlock(); return }
        let chunk = unacked.prefix(mss)
        let segment = packet(seq: sndUna, flags: TCPSegment.ack | TCPSegment.psh, payload: Data(chunk))
        lastProgress = Date()
        cond.unlock()
        try? tunnel.sendPacket(segment)
    }

    /// False once the connection was reset or closed.
    var isOpen: Bool { cond.lock(); defer { cond.unlock() }; return state == .established && failure == nil }

    func fail(_ reason: NativeError) {
        cond.lock()
        if failure == nil { failure = reason }
        state = .closed
        cond.broadcast()
        cond.unlock()
    }

    // MARK: ByteStream

    func read(max: Int) throws -> Data {
        cond.lock()
        defer { cond.unlock() }
        while received.isEmpty && !peerFinished && failure == nil { cond.wait() }
        if !received.isEmpty {
            let out = received.prefix(max)
            received.removeFirst(out.count)
            return Data(out)
        }
        if peerFinished { return Data() }
        throw failure ?? NativeError("closed")
    }

    func write(_ data: Data) throws {
        sendLock.lock(); defer { sendLock.unlock() }
        var offset = 0
        var blockedSince = Date()
        while offset < data.count {
            cond.lock()
            var chunkSize = 0
            while failure == nil && state == .established {
                let inFlight = Int(sndNxt &- sndUna)
                chunkSize = min(mss, data.count - offset, Int(sndWnd) - inFlight)
                if chunkSize > 0 { break }
                // A busy iPhone can stop taking data (loading the developer tools does that): don't wait forever.
                // The rest of this message can't follow later, so the connection ends here.
                if Date().timeIntervalSince(blockedSince) > Self.writeTimeout {
                    failure = .stoppedResponding
                    state = .closed
                    let reset = packet(seq: sndNxt, flags: TCPSegment.rst | TCPSegment.ack)
                    cond.broadcast()
                    cond.unlock()
                    try? tunnel.sendPacket(reset)
                    throw NativeError.stoppedResponding
                }
                cond.wait(until: Date().addingTimeInterval(0.5))
            }
            if let failure { cond.unlock(); throw failure }
            guard state == .established else { cond.unlock(); throw NativeError("the connection is closed") }
            let chunk = data.subdata(in: data.startIndex + offset ..< data.startIndex + offset + chunkSize)
            let segment = packet(seq: sndNxt, flags: TCPSegment.ack | TCPSegment.psh, payload: chunk)
            if unacked.isEmpty { lastProgress = Date() }
            unacked.append(chunk)
            sndNxt &+= UInt32(chunkSize)
            cond.unlock()
            try tunnel.sendPacket(segment)
            offset += chunkSize
            blockedSince = Date()
        }
    }

    func close() {
        cond.lock()
        let wasOpen = state == .established
        let segment = wasOpen ? packet(seq: sndNxt, flags: TCPSegment.fin | TCPSegment.ack) : nil
        if wasOpen { sndNxt &+= 1 }
        state = .closed
        if failure == nil { failure = NativeError("closed") }
        cond.broadcast()
        cond.unlock()
        if let segment { try? tunnel.sendPacket(segment) }
        tunnel.remove(self)
    }
}
