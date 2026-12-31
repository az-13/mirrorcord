import Darwin
import Foundation
import QuartzCore

/// Starts `helper/mirrorcord_helper.py` (built on the open-source pymobiledevice3) and talks to it over a
/// loopback socket. The helper relays touches, buttons and typing to the iPhone's own CoreDevice input
/// services, the same ones Xcode uses, so no app has to be installed on the phone.
final class TouchHelper {
    struct Paths {
        let python: URL
        let script: URL
        let home: URL
    }

    /// Where the one-time setup (`install-helper.sh`) puts the helper's Python environment for an installed app.
    static var installDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Mirrorcord/helper", isDirectory: true)
    }

    /// The setup script shipped inside the app.
    static var installerScript: URL? { Bundle.main.url(forResource: "install-helper", withExtension: "sh") }

    /// Finds a helper environment: the remembered folder, a source checkout (`<project>/build/Mirrorcord.app` ->
    /// `<project>/helper`), or the installed one in Application Support. The script comes from that folder if it has
    /// one, otherwise from inside the app.
    static func locate() -> Paths? {
        let fm = FileManager.default
        var candidates: [URL] = []
        if let saved = UserDefaults.standard.string(forKey: "helperDir") { candidates.append(URL(fileURLWithPath: saved)) }
        candidates.append(Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("helper", isDirectory: true))
        candidates.append(installDir)
        // Set up before the app was renamed (Pocketpane 1.0).
        candidates.append(installDir.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Pocketpane/helper", isDirectory: true))
        let bundled = Bundle.main.url(forResource: "mirrorcord_helper", withExtension: "py")
        for dir in candidates {
            let python = dir.appendingPathComponent(".venv/bin/python")
            guard fm.isExecutableFile(atPath: python.path), hasPymobiledevice3(dir.appendingPathComponent(".venv"))
            else { continue }
            let local = dir.appendingPathComponent("mirrorcord_helper.py")
            guard let script = fm.fileExists(atPath: local.path) ? local : bundled else { continue }
            UserDefaults.standard.set(dir.path, forKey: "helperDir")
            return Paths(python: python, script: script, home: dir.appendingPathComponent("home", isDirectory: true))
        }
        return nil
    }

    /// Setup creates the environment's python first and installs pymobiledevice3 last, so a setup that's still
    /// running, or was stopped midway, leaves a python that can't run the helper. pip writes a package's RECORD file
    /// after all of its other files.
    private static func hasPymobiledevice3(_ venv: URL) -> Bool {
        let lib = venv.appendingPathComponent("lib")
        let fm = FileManager.default
        for version in (try? fm.contentsOfDirectory(atPath: lib.path)) ?? [] where version.hasPrefix("python") {
            let packages = lib.appendingPathComponent(version).appendingPathComponent("site-packages")
            for name in (try? fm.contentsOfDirectory(atPath: packages.path)) ?? []
            where name.hasPrefix("pymobiledevice3-") && name.hasSuffix(".dist-info") {
                if fm.fileExists(atPath: packages.appendingPathComponent(name).appendingPathComponent("RECORD").path) {
                    return true
                }
            }
        }
        return false
    }

    struct HelperError: LocalizedError {
        let message: String
        var notInstalled = false
        var errorDescription: String? { message }
    }

    /// Called on the main queue when the helper process ends (with its last error line, if any).
    var onExit: ((String) -> Void)?
    /// Called on the main queue for every reply: (kind, round-trip ms, reply).
    var onReply: ((String, Double, [String: Any]) -> Void)?

    private var process: Process?
    private var stdinPipe: Pipe?
    private var socketFD: Int32 = -1
    private let writeQueue = DispatchQueue(label: "io.github.az-13.mirrorcord.helper.write", qos: .userInteractive)
    private let lock = NSLock()
    private var nextID = 1
    private var pending: [Int: (kind: String, start: CFTimeInterval)] = [:]
    private var lastErrorLine = ""
    private(set) var isRunning = false

    /// Launches the helper and waits (off the main thread) until it says READY or fails.
    func start(udid: String?) async throws {
        guard let paths = Self.locate() else {
            throw HelperError(message: "the Python engine isn't set up yet. Click the hand button above the picture to set it up", notInstalled: true)
        }
        try? FileManager.default.createDirectory(at: paths.home, withIntermediateDirectories: true)
        let process = Process()
        process.executableURL = paths.python
        process.arguments = [paths.script.path] + (udid.map { ["--udid", $0] } ?? [])
        process.environment = [
            "HOME": paths.home.path,               // keep pymobiledevice3's files inside the helper folder
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "PYTHONUNBUFFERED": "1",
            "LANG": "en_US.UTF-8",
        ]
        let stdinPipe = Pipe(), stdoutPipe = Pipe(), stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            for line in text.split(separator: "\n") where !line.isEmpty {
                Log.info(String(line))
                if line.localizedCaseInsensitiveContains("error") || line.contains("Exception") {
                    self?.lock.lock(); self?.lastErrorLine = String(line); self?.lock.unlock()
                }
            }
        }
        process.terminationHandler = { [weak self] p in
            guard let self else { return }
            self.lock.lock(); let reason = self.lastErrorLine; self.lock.unlock()
            Log.info("touch helper exited (status \(p.terminationStatus))")
            self.closeSocket()
            self.isRunning = false
            DispatchQueue.main.async { self.onExit?(reason.isEmpty ? "the touch helper stopped (status \(p.terminationStatus))" : reason) }
        }
        try process.run()
        self.process = process
        self.stdinPipe = stdinPipe
        Log.info("touch helper started (pid \(process.processIdentifier))")

        // First line on stdout: "READY <port>" or "ERROR <reason>". Mounting the developer image can take ~30 s.
        let line: String = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let handle = stdoutPipe.fileHandleForReading
                var buffer = Data()
                while true {
                    let chunk = handle.availableData
                    if chunk.isEmpty { break }
                    buffer.append(chunk)
                    if let nl = buffer.firstIndex(of: 10) {
                        continuation.resume(returning: String(decoding: buffer[..<nl], as: UTF8.self))
                        return
                    }
                }
                continuation.resume(throwing: HelperError(message: "the touch helper stopped before it was ready"))
            }
        }
        guard line.hasPrefix("READY "), let port = UInt16(line.dropFirst(6).trimmingCharacters(in: .whitespaces)) else {
            stop()
            throw HelperError(message: line.hasPrefix("ERROR ") ? String(line.dropFirst(6)) : "unexpected helper output: \(line)")
        }
        try connect(port: port)
        isRunning = true
    }

    func stop() {
        isRunning = false
        try? stdinPipe?.fileHandleForWriting.close()   // the helper exits when its stdin closes
        if let process, process.isRunning {
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) { if process.isRunning { process.terminate() } }
        }
        closeSocket()
        process = nil
        stdinPipe = nil
    }

    /// Sends one message. With `kind`, a reply is requested and its round trip is reported through `onReply`.
    func send(_ message: [String: Any], kind: String? = nil) {
        var msg = message
        if let kind {
            lock.lock()
            let id = nextID
            nextID += 1
            pending[id] = (kind, CACurrentMediaTime())
            lock.unlock()
            msg["id"] = id
        }
        guard let data = try? JSONSerialization.data(withJSONObject: msg) else { return }
        writeQueue.async { [weak self] in
            guard let self, self.socketFD >= 0 else { return }
            try? USBMux.writeAll(self.socketFD, data + Data([10]))
        }
    }

    // MARK: Socket

    private func connect(port: UInt16) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw HelperError(message: "socket() failed") }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard ok == 0 else { close(fd); throw HelperError(message: "could not reach the touch helper") }
        var on: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        socketFD = fd
        let thread = Thread { [weak self] in self?.readReplies(fd) }
        thread.name = "Mirrorcord helper replies"
        thread.start()
    }

    private func closeSocket() {
        writeQueue.async { [weak self] in
            guard let self, self.socketFD >= 0 else { return }
            shutdown(self.socketFD, SHUT_RDWR)
            close(self.socketFD)
            self.socketFD = -1
        }
    }

    private func readReplies(_ fd: Int32) {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let n = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return }
            buffer.append(contentsOf: chunk[0..<n])
            while let nl = buffer.firstIndex(of: 10) {
                let line = buffer[buffer.startIndex..<nl]
                buffer.removeSubrange(buffer.startIndex...nl)
                guard let reply = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                      let id = reply["id"] as? Int else { continue }
                lock.lock(); let entry = pending.removeValue(forKey: id); lock.unlock()
                guard let entry else { continue }
                let ms = (CACurrentMediaTime() - entry.start) * 1000
                DispatchQueue.main.async { self.onReply?(entry.kind, ms, reply) }
            }
        }
    }
}

/// Runs the bundled one-time setup (`install-helper.sh`) and reports the result on the main queue.
final class HelperInstaller {
    /// Called on the main queue when setup ends: (succeeded, message for the user).
    var onFinish: ((Bool, String) -> Void)?
    /// Called on the main queue for each "STEP …" line the script prints.
    var onStep: ((String) -> Void)?
    private(set) var currentStep: String?
    private var process: Process?
    private let tail = LockedBox<[String]>([])
    private let failure = LockedBox<String?>(nil)
    var isRunning: Bool { process != nil }

    func start(script: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [script.path]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/Library/Frameworks/Python.framework/Versions/Current/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        process.environment = env
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        let tail = self.tail, failure = self.failure
        failure.modify { $0 = nil }
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            for line in text.split(separator: "\n") where !line.isEmpty {
                Log.info("setup: \(line)")
                tail.modify { $0 = Array(($0 + [String(line)]).suffix(6)) }
                if line.hasPrefix("FAIL ") { failure.modify { $0 = String(line.dropFirst(5)) } }
                if line.hasPrefix("STEP ") {
                    let step = String(line.dropFirst(5))
                    DispatchQueue.main.async { self?.currentStep = step; self?.onStep?(step) }
                }
            }
        }
        process.terminationHandler = { [weak self] p in
            pipe.fileHandleForReading.readabilityHandler = nil
            let ok = p.terminationStatus == 0
            let message = failure.value ?? "Setup stopped unexpectedly:\n" + tail.value.joined(separator: "\n")
            Log.info("setup finished with status \(p.terminationStatus)")
            DispatchQueue.main.async {
                guard let self else { return }
                self.process = nil
                self.currentStep = nil
                self.onFinish?(ok, ok ? "" : message)
            }
        }
        Log.info("setup: running \(script.path)")
        try process.run()
        self.process = process
    }
}
