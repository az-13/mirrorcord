import Foundation

/// Over Wi-Fi the iPhone asks heartbeatd to watch the Mac: it sends "Marco" every few seconds on
/// `com.apple.mobile.heartbeat` and expects "Polo" back. Without that exchange it closes the CoreDevice tunnel right
/// after it opens. (Over USB none is needed.)
final class Heartbeat {
    static let serviceName = "com.apple.mobile.heartbeat"

    private let stream: ByteStream
    private let lock = NSLock()
    private var closed = false
    private(set) var lastMarco = Date()

    init(lockdown: Lockdown) throws {
        stream = try lockdown.connect(try lockdown.startService(Self.serviceName))
        let thread = Thread { [weak self] in self?.run() }
        thread.name = "Mirrorcord heartbeat"
        thread.qualityOfService = .utility
        thread.start()
    }

    private func run() {
        do {
            while true {
                let message = try Lockdown.receivePlist(from: stream)
                lock.lock(); lastMarco = Date(); lock.unlock()
                if message["Command"] as? String == "Marco" { try Lockdown.sendPlist(["Command": "Polo"], on: stream) }
            }
        } catch {
            lock.lock(); let quiet = closed; lock.unlock()
            if !quiet { Log.info("Wi-Fi heartbeat ended: \(error.localizedDescription)") }
        }
    }

    func close() {
        lock.lock(); closed = true; lock.unlock()
        stream.close()
    }
}
