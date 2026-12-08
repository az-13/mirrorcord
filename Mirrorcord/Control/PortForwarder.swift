import Darwin
import Foundation

/// Forwards 127.0.0.1:<localPort> to <remotePort> on the USB-connected iPhone through usbmuxd,
/// like `iproxy`, but built in so the user has nothing extra to run. Only listens on loopback.
final class PortForwarder {
    let remotePort: UInt16
    private(set) var localPort: UInt16 = 0
    /// Which usbmuxd device to forward to; asked fresh for every new connection.
    var deviceIDProvider: () -> Int?

    private var listenFD: Int32 = -1
    private var running = false

    init(remotePort: UInt16, deviceIDProvider: @escaping () -> Int?) {
        self.remotePort = remotePort
        self.deviceIDProvider = deviceIDProvider
    }

    deinit { stop() }

    /// Binds to `preferredPort` if free, otherwise to any free port. Returns the bound port.
    @discardableResult
    func start(preferredPort: UInt16) throws -> UInt16 {
        if running { return localPort }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw USBMux.MuxError.socket("listen socket failed") }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        func bind(_ port: UInt16) -> Bool {
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            return withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            } == 0
        }
        guard bind(preferredPort) || bind(0) else {
            close(fd)
            throw USBMux.MuxError.socket("cannot bind a local port")
        }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        guard listen(fd, 16) == 0 else { close(fd); throw USBMux.MuxError.socket("listen failed") }
        listenFD = fd
        localPort = UInt16(bigEndian: bound.sin_port)
        running = true
        let thread = Thread { [weak self] in self?.acceptLoop(fd) }
        thread.name = "Mirrorcord forwarder :\(localPort)"
        thread.start()
        Log.info("forwarding 127.0.0.1:\(localPort) -> iPhone:\(remotePort)")
        return localPort
    }

    func stop() {
        guard running else { return }
        running = false
        shutdown(listenFD, SHUT_RDWR)
        close(listenFD)
        listenFD = -1
    }

    private func acceptLoop(_ fd: Int32) {
        while running {
            let client = accept(fd, nil, nil)
            if client < 0 {
                if errno == EINTR { continue }
                break
            }
            var on: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(client, IPPROTO_TCP, TCP_NODELAY, &on, socklen_t(MemoryLayout<Int32>.size))
            guard let deviceID = deviceIDProvider() else { close(client); continue }
            let remote: Int32
            do {
                remote = try USBMux.connect(deviceID: deviceID, port: remotePort)
            } catch {
                close(client)
                continue
            }
            let pair = SocketPair(a: client, b: remote)
            Thread.detachNewThread { pair.pump(from: client, to: remote) }
            Thread.detachNewThread { pair.pump(from: remote, to: client) }
        }
    }
}

/// Copies bytes both ways and closes both ends once either side hangs up.
private final class SocketPair {
    let a: Int32, b: Int32
    private let lock = NSLock()
    private var closed = false

    init(a: Int32, b: Int32) { self.a = a; self.b = b }

    func pump(from source: Int32, to destination: Int32) {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = buffer.withUnsafeMutableBytes { read(source, $0.baseAddress, $0.count) }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { break }
            var offset = 0
            var failed = false
            while offset < n {
                let w = buffer.withUnsafeBytes { write(destination, $0.baseAddress!.advanced(by: offset), n - offset) }
                if w < 0 { if errno == EINTR { continue }; failed = true; break }
                offset += w
            }
            if failed { break }
        }
        closeBoth()
    }

    private func closeBoth() {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        shutdown(a, SHUT_RDWR); shutdown(b, SHUT_RDWR)
        close(a); close(b)
    }
}
