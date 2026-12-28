import Darwin
import Foundation
import Security

/// A blocking, bidirectional byte stream.
protocol ByteStream: AnyObject {
    /// Reads at least one byte (up to `max`); returns an empty Data at end of stream.
    func read(max: Int) throws -> Data
    func write(_ data: Data) throws
    func close()
}

/// A connection to a service on the iPhone.
protocol ServiceStream: ByteStream {
    /// Reads that get nothing for this many seconds fail. nil: they wait forever.
    func setReadTimeout(_ seconds: Int?)
}

extension ByteStream {
    func readExactly(_ count: Int) throws -> Data {
        var out = Data()
        while out.count < count {
            let chunk = try read(max: count - out.count)
            if chunk.isEmpty { throw NativeError("the connection closed") }
            out.append(chunk)
        }
        return out
    }
}

struct NativeError: LocalizedError, CustomStringConvertible {
    let message: String
    /// The iPhone didn't answer, or didn't take what was sent, in time. That can clear on its own, unlike a clear no.
    let stalled: Bool
    init(_ message: String, stalled: Bool = false) { self.message = message; self.stalled = stalled }
    static let stoppedResponding = NativeError("the iPhone stopped responding", stalled: true)
    var errorDescription: String? { message }
    var description: String { message }
}

/// A plain socket (for example one usbmuxd connected to a port on the iPhone).
final class SocketStream: ServiceStream {
    let fd: Int32
    /// A write gave up (see setWriteTimeout).
    fileprivate(set) var writeStalled = false
    private var closed = false
    init(fd: Int32) { self.fd = fd }
    deinit { close() }

    func read(max: Int) throws -> Data {
        var buffer = [UInt8](repeating: 0, count: max)
        while true {
            let n = Darwin.read(fd, &buffer, max)
            if n < 0 && errno == EINTR { continue }
            if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) { throw NativeError.stoppedResponding }
            if n < 0 { throw NativeError("read: \(String(cString: strerror(errno)))") }
            return Data(buffer[0..<n])
        }
    }

    func write(_ data: Data) throws {
        guard !closed else { throw NativeError("the connection is closed") }
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if n < 0 && errno == EINTR { continue }
                if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) { writeStalled = true; throw NativeError.stoppedResponding }
                if n < 0 { throw NativeError("write: \(String(cString: strerror(errno)))") }
                offset += n
            }
        }
    }

    /// A blocking read that gets nothing for this long fails (a TLS stream doesn't use this: it polls instead).
    func setReadTimeout(_ seconds: Int?) { setTimeout(SO_RCVTIMEO, seconds ?? 0) }

    /// A write that can't send anything for this long fails. The stream is of no use then: part of it may have gone.
    func setWriteTimeout(_ seconds: Int) { setTimeout(SO_SNDTIMEO, seconds) }

    private func setTimeout(_ option: Int32, _ seconds: Int) {
        guard !closed else { return }
        var timeout = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, option, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }

    /// Ends the connection, and with it a read or write that's waiting, but keeps the socket until close().
    func hangUp() { if !closed { shutdown(fd, SHUT_RDWR) } }

    /// Waits until the socket has something to read (or was closed). `timeoutMs` -1 waits forever.
    func waitReadable(timeoutMs: Int32) -> Bool {
        var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        while true {
            let n = poll(&p, 1, timeoutMs)
            if n < 0 && errno == EINTR { continue }
            return n > 0
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        shutdown(fd, SHUT_RDWR)
        Darwin.close(fd)
    }
}

/// TLS on top of a socket, as lockdown wants it: the client presents the certificate and key from the pair record that
/// macOS saved when the iPhone was trusted, and the device's self-signed certificate is accepted as is.
///
/// Uses Secure Transport (deprecated, but present through macOS 15) because it can run over our own socket after a
/// plain-text start. The identity is built in memory, so nothing touches the keychain.
final class TLSStream: ServiceStream {
    private let socket: SocketStream
    private let context: SSLContext
    private let lock = NSLock()   // Secure Transport contexts aren't thread safe; reads and writes take turns
    private var readTimeoutMs: Int32 = -1   // -1 = wait forever (default); set so a stalled read can't hang forever
    private var writeFailed = false, closed = false

    init(socket: SocketStream, certificatePEM: Data, privateKeyPEM: Data) throws {
        self.socket = socket
        guard let context = SSLCreateContext(nil, .clientSide, .streamType) else { throw NativeError("TLS: no context") }
        self.context = context
        let identity = try Self.identity(certificatePEM: certificatePEM, privateKeyPEM: privateKeyPEM)
        var status = SSLSetIOFuncs(context, tlsRead, tlsWrite)
        guard status == errSecSuccess else { throw NativeError("TLS: SSLSetIOFuncs \(status)") }
        status = SSLSetConnection(context, Unmanaged.passUnretained(socket).toOpaque())
        guard status == errSecSuccess else { throw NativeError("TLS: SSLSetConnection \(status)") }
        SSLSetProtocolVersionMin(context, .tlsProtocol12)
        SSLSetSessionOption(context, .breakOnServerAuth, true)   // the device's certificate is self-signed
        status = SSLSetCertificate(context, [identity] as CFArray)
        guard status == errSecSuccess else { throw NativeError("TLS: SSLSetCertificate \(status)") }
        while true {
            status = SSLHandshake(context)
            if status == errSSLPeerAuthCompleted { continue }
            if status == errSSLWouldBlock {
                guard socket.waitReadable(timeoutMs: 10_000) else { throw NativeError("TLS handshake timed out", stalled: true) }
                continue
            }
            break
        }
        guard status == errSecSuccess else {
            if socket.writeStalled { throw NativeError.stoppedResponding }
            throw NativeError("TLS handshake failed (\(status))")
        }
    }

    /// The socket is read without blocking inside Secure Transport (the callback says "would block" when nothing is
    /// waiting), so the lock is only held while a record is decrypted and a writer is never stuck behind a reader.
    func read(max: Int) throws -> Data {
        var buffer = [UInt8](repeating: 0, count: max)
        while true {
            var processed = 0
            lock.lock()
            let status = SSLRead(context, &buffer, max, &processed)
            lock.unlock()
            if processed > 0 { return Data(buffer[0..<processed]) }
            switch status {
            case errSSLWouldBlock:
                if !socket.waitReadable(timeoutMs: readTimeoutMs) { throw NativeError.stoppedResponding }
            case errSSLClosedGraceful, errSSLClosedNoNotify, errSSLClosedAbort: return Data()
            default: throw NativeError("TLS read failed (\(status))")
            }
        }
    }

    /// Makes reads give up after `seconds` rather than waiting forever, so a request on this stream can't hang if the
    /// iPhone stops answering. Mirrors `SocketStream.setReadTimeout`; here it bounds the poll wait on would-block.
    func setReadTimeout(_ seconds: Int?) { readTimeoutMs = seconds.map { Int32($0 * 1000) } ?? -1 }

    func write(_ data: Data) throws {
        lock.lock(); defer { lock.unlock() }
        guard !closed, !writeFailed else { throw NativeError("the connection is closed") }
        var offset = 0
        while offset < data.count {
            var processed = 0
            let status = data.withUnsafeBytes { raw in
                SSLWrite(context, raw.baseAddress!.advanced(by: offset), data.count - offset, &processed)
            }
            offset += processed
            if status != errSecSuccess && status != errSSLWouldBlock {
                writeFailed = true   // part of a record may have gone, so nothing can follow it
                throw socket.writeStalled ? NativeError.stoppedResponding : NativeError("TLS write failed (\(status))")
            }
        }
    }

    func close() {
        if !lock.lock(before: Date().addingTimeInterval(1)) {
            socket.hangUp()   // a write is stuck: this ends it
            lock.lock()
        } else if !closed, !writeFailed {
            socket.setWriteTimeout(2)
            SSLClose(context)
        }
        closed = true
        lock.unlock()
        socket.close()
    }

    // MARK: Identity from PEM, in memory

    private typealias SecIdentityCreateFn = @convention(c) (CFAllocator?, SecCertificate, SecKey) -> Unmanaged<SecIdentity>?

    static func identity(certificatePEM: Data, privateKeyPEM: Data) throws -> SecIdentity {
        guard let certDER = pemBody(certificatePEM), let cert = SecCertificateCreateWithData(nil, certDER as CFData) else {
            throw NativeError("TLS: the pair record's certificate can't be read")
        }
        guard var keyDER = pemBody(privateKeyPEM) else { throw NativeError("TLS: the pair record's key can't be read") }
        if String(decoding: privateKeyPEM, as: UTF8.self).contains("BEGIN PRIVATE KEY") {
            keyDER = try pkcs8ToPKCS1(keyDER)
        }
        var error: Unmanaged<CFError>?
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPrivate]
        guard let key = SecKeyCreateWithData(keyDER as CFData, attributes as CFDictionary, &error) else {
            throw NativeError("TLS: the pair record's key is not usable (\(error?.takeRetainedValue().localizedDescription ?? "?"))")
        }
        // SecIdentityCreate pairs a certificate with a key without a keychain. It is exported by Security.framework but
        // not in the public headers, so it is looked up at run time.
        guard let handle = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_NOW),
              let symbol = dlsym(handle, "SecIdentityCreate") else { throw NativeError("TLS: SecIdentityCreate is missing") }
        let create = unsafeBitCast(symbol, to: SecIdentityCreateFn.self)
        guard let identity = create(nil, cert, key)?.takeRetainedValue() else { throw NativeError("TLS: no identity") }
        return identity
    }

    static func pemBody(_ pem: Data) -> Data? {
        let text = String(decoding: pem, as: UTF8.self)
        let base64 = text.split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()
        return Data(base64Encoded: base64.trimmingCharacters(in: .whitespacesAndNewlines),
                    options: .ignoreUnknownCharacters)
    }

    /// PKCS#8 wraps the PKCS#1 key: SEQUENCE { INTEGER 0, SEQUENCE { OID, NULL }, OCTET STRING { pkcs1 } }.
    static func pkcs8ToPKCS1(_ der: Data) throws -> Data {
        let b = [UInt8](der)
        var i = 0
        func header() throws -> (tag: UInt8, length: Int) {
            guard i + 2 <= b.count else { throw NativeError("TLS: bad key") }
            let tag = b[i]; var length = Int(b[i + 1]); i += 2
            if length & 0x80 != 0 {
                let n = length & 0x7F; length = 0
                for _ in 0..<n { guard i < b.count else { throw NativeError("TLS: bad key") }; length = length << 8 | Int(b[i]); i += 1 }
            }
            return (tag, length)
        }
        _ = try header()                       // outer SEQUENCE
        let version = try header(); i += version.length
        let algorithm = try header(); i += algorithm.length
        let octets = try header()
        guard octets.tag == 0x04, i + octets.length <= b.count else { throw NativeError("TLS: bad key") }
        return Data(b[i..<i + octets.length])
    }
}

private func tlsRead(_ connection: SSLConnectionRef, _ data: UnsafeMutableRawPointer, _ length: UnsafeMutablePointer<Int>) -> OSStatus {
    let socket = Unmanaged<SocketStream>.fromOpaque(connection).takeUnretainedValue()
    let wanted = length.pointee
    var done = 0
    while done < wanted {
        let n = recv(socket.fd, data.advanced(by: done), wanted - done, MSG_DONTWAIT)
        if n < 0 && errno == EINTR { continue }
        if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) { length.pointee = done; return errSSLWouldBlock }
        if n <= 0 { length.pointee = done; return n == 0 ? errSSLClosedGraceful : errSecIO }
        done += n
    }
    length.pointee = done
    return errSecSuccess
}

private func tlsWrite(_ connection: SSLConnectionRef, _ data: UnsafeRawPointer, _ length: UnsafeMutablePointer<Int>) -> OSStatus {
    let socket = Unmanaged<SocketStream>.fromOpaque(connection).takeUnretainedValue()
    let wanted = length.pointee
    var done = 0
    while done < wanted {
        let n = Darwin.write(socket.fd, data.advanced(by: done), wanted - done)
        if n < 0 && errno == EINTR { continue }
        if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) { socket.writeStalled = true }
        if n <= 0 { length.pointee = done; return errSecIO }
        done += n
    }
    length.pointee = done
    return errSecSuccess
}
