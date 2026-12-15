import AppKit
import Foundation

/// The Mac's AirDrop radio (`awdl0`) takes the Wi-Fi card away for a moment about twice a second, which shows as
/// stutter in the Wi-Fi picture (measured in tools/wifi-test: 2.3 hiccups a second with it on, none with it off).
///
/// Opt-in, off by default. Once the user agrees, Mirrorcord installs a sudoers rule that lets their account run
/// exactly `ifconfig awdl0 down` and `ifconfig awdl0 up` without a password (macOS asks for the password once, in its
/// own dialog). From the first Wi-Fi picture on, the radio is held off until Mirrorcord quits: a picture that drops
/// and comes back, or a switch to the cable, doesn't turn it on in between. macOS turns it back on now and then
/// (AirDrop, Handoff, a nearby device); the kernel says so on a routing socket the moment it happens, and Mirrorcord
/// switches it off again straight away (about 20 ms, the time sudo takes), with a check every second as a backstop.
/// It's turned back on when Mirrorcord quits, or when the user turns the pause off. A crash leaves it off until the
/// next launch (which turns it back on) or a restart.
final class AirDropRadio {
    static let shared = AirDropRadio()

    static let rulePath = "/etc/sudoers.d/mirrorcord-airdrop-radio"
    private static let wantedKey = "pauseAirDropRadio"
    private static let pausedKey = "airDropRadioPausedByMirrorcord"
    static let offerKey = "airDropRadioOfferAnswered"

    private let queue = DispatchQueue(label: "io.github.az-13.mirrorcord.airdrop", qos: .userInitiated)
    /// Wi-Fi has been used in this run: hold the radio off until quit (queue only).
    private var holding = false
    private var timer: DispatchSourceTimer?
    private var routeSocket: Int32 = -1
    private var ruleChecked = false
    // How often macOS turned it back on, for the log (queue only).
    private var repauses = 0
    private var slowestRepause: Double = 0
    private var lastRepauseLog: CFTimeInterval = 0

    /// The user's choice: pause the radio while mirroring over Wi-Fi.
    var isWanted: Bool {
        get { UserDefaults.standard.bool(forKey: Self.wantedKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.wantedKey)
            queue.async { [self] in
                if !newValue { resumeNow() } else if holding { pauseNow() }
            }
        }
    }

    /// After a crash or a forced quit: turn back on a radio this app left off.
    func recoverAtLaunch() {
        guard UserDefaults.standard.bool(forKey: Self.pausedKey) else { return }
        Log.info("AirDrop radio: an earlier run left it paused; turning it back on")
        queue.async { [self] in resumeNow(force: true) }
    }

    /// Wi-Fi mirroring started (true) or stopped (false). Once started, the radio stays off until Mirrorcord quits:
    /// stopping doesn't turn it back on.
    func setMirroringOverWiFi(_ on: Bool) {
        guard on else { return }
        queue.async { [self] in
            holding = true
            if isWanted { pauseNow() }
        }
    }

    /// For app quit: back on before the process goes.
    func resumeBeforeQuit() {
        queue.sync {
            holding = false
            resumeNow()
        }
    }

    // MARK: State of the radio and the rule

    /// True when the radio is up (it carries no traffic while idle, but still takes the Wi-Fi card away). Read in
    /// this process, from the interface's flags: cheap enough to ask every second.
    static func isUp() -> Bool {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return false }
        defer { freeifaddrs(list) }
        var entry = list
        while let ifa = entry {
            if strcmp(ifa.pointee.ifa_name, "awdl0") == 0 { return ifa.pointee.ifa_flags & UInt32(IFF_UP) != 0 }
            entry = ifa.pointee.ifa_next
        }
        return false
    }

    /// The rule is installed and works for this user: no password needed.
    static func ruleWorks() -> Bool {
        run("/usr/bin/sudo", ["-n", "-l", "/sbin/ifconfig", "awdl0", "down"]).status == 0
    }

    // MARK: Holding it off (queue)

    private func pauseNow() {
        if !ruleChecked {
            guard Self.ruleWorks() else {
                Log.error("AirDrop radio: the permission isn't set up; leaving the radio alone")
                return
            }
            ruleChecked = true
        }
        // Already off before: left as it is, and not turned on afterwards (only a radio this app paused is).
        if Self.isUp(), Self.run("/usr/bin/sudo", ["-n", "/sbin/ifconfig", "awdl0", "down"]).status == 0 {
            UserDefaults.standard.set(true, forKey: Self.pausedKey)
            Log.info("AirDrop radio: paused; it stays off until Mirrorcord quits")
        }
        watch()
    }

    /// macOS turned the radio on again: off again, at once.
    private func pauseAgain() {
        guard holding, isWanted, Self.isUp() else { return }
        let started = CACurrentMediaTime()
        guard Self.run("/usr/bin/sudo", ["-n", "/sbin/ifconfig", "awdl0", "down"]).status == 0 else { return }
        let ms = (CACurrentMediaTime() - started) * 1000
        UserDefaults.standard.set(true, forKey: Self.pausedKey)
        repauses += 1
        slowestRepause = max(slowestRepause, ms)
        let now = CACurrentMediaTime()
        if repauses == 1 && lastRepauseLog == 0 {
            Log.info("AirDrop radio: macOS turned it back on; off again in \(Int(ms)) ms")
            lastRepauseLog = now
            repauses = 0
            slowestRepause = 0
        } else if now - lastRepauseLog >= 60 {
            Log.info("AirDrop radio: macOS turned it back on \(repauses) times in the last minute; off again each time (slowest \(Int(slowestRepause)) ms)")
            lastRepauseLog = now
            repauses = 0
            slowestRepause = 0
        }
    }

    /// Watches the radio: the kernel's routing socket reports every change of its flags as it happens, and a check
    /// every second catches anything missed.
    private func watch() {
        if timer == nil {
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(100))
            t.setEventHandler { [weak self] in self?.pauseAgain() }
            timer = t
            t.resume()
        }
        guard routeSocket < 0 else { return }
        let fd = socket(PF_ROUTE, SOCK_RAW, 0)
        guard fd >= 0 else { Log.error("AirDrop radio: no routing socket; checking every second instead"); return }
        routeSocket = fd
        let index = if_nametoindex("awdl0")
        let thread = Thread { [weak self] in
            var buffer = [UInt8](repeating: 0, count: 2048)
            while true {
                let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return }   // closed: watching stopped
                // struct if_msghdr: length (2), version (1), type (1), addrs (4), flags (4), index (2). Little-endian.
                guard n >= 14, buffer[3] == 0x0e else { continue }   // RTM_IFINFO
                let flags = UInt32(buffer[8]) | UInt32(buffer[9]) << 8 | UInt32(buffer[10]) << 16 | UInt32(buffer[11]) << 24
                let ifIndex = UInt32(buffer[12]) | UInt32(buffer[13]) << 8
                guard ifIndex == index, flags & UInt32(IFF_UP) != 0 else { continue }
                self?.queue.async { self?.pauseAgain() }
            }
        }
        thread.name = "AirDrop radio watch"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    private func stopWatching() {
        timer?.cancel()
        timer = nil
        if routeSocket >= 0 {
            close(routeSocket)   // ends the watching thread's read
            routeSocket = -1
        }
    }

    private func resumeNow(force: Bool = false) {
        stopWatching()
        guard force || UserDefaults.standard.bool(forKey: Self.pausedKey) else { return }
        if Self.run("/usr/bin/sudo", ["-n", "/sbin/ifconfig", "awdl0", "up"]).status == 0 {
            Log.info("AirDrop radio: back on")
        } else {
            Log.error("AirDrop radio: couldn't turn it back on (a restart does)")
        }
        UserDefaults.standard.removeObject(forKey: Self.pausedKey)
    }

    // MARK: One-time permission

    /// Installs the rule, after macOS's own password dialog. Checked with visudo first: a broken rules file would
    /// stop sudo working for everyone. Main thread (the dialog belongs to this app); blocks while it shows.
    @discardableResult
    static func installRule() -> Result<Void, Error> {
        let user = NSUserName()
        guard user.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil else {
            return .failure(NativeError("this account's name can't be put in the rule"))
        }
        let rule = "\(user) ALL=(root) NOPASSWD: /sbin/ifconfig awdl0 down, /sbin/ifconfig awdl0 up"
        let shell = """
        set -e; t=$(/usr/bin/mktemp); /usr/bin/printf '%s\\n' '\(rule)' > "$t"; \
        /usr/sbin/visudo -cf "$t" >/dev/null; \
        /usr/bin/install -m 0440 -o root -g wheel "$t" \(rulePath); /bin/rm -f "$t"
        """
        let escaped = shell.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let prompt = "Mirrorcord wants to pause your Mac's AirDrop radio while mirroring over Wi-Fi."
        let source = "do shell script \"\(escaped)\" with prompt \"\(prompt)\" with administrator privileges"
        var error: NSDictionary?
        NSAppleScript(source: source)?.executeAndReturnError(&error)
        if let error {
            let cancelled = (error[NSAppleScript.errorNumber] as? Int) == -128
            return .failure(NativeError(cancelled ? "CANCELLED" : (error[NSAppleScript.errorMessage] as? String ?? "the setup didn't finish")))
        }
        guard ruleWorks() else { return .failure(NativeError("the permission was added, but macOS isn't using it")) }
        Log.info("AirDrop radio: permission installed")
        return .success(())
    }

    @discardableResult
    static func run(_ path: String, _ arguments: [String]) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return (-1, "") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
