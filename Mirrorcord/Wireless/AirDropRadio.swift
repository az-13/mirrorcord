import AppKit
import Foundation

/// The Mac's AirDrop radio (`awdl0`) takes the Wi-Fi card away for a moment about twice a second, which shows as
/// stutter in the Wi-Fi picture (measured in tools/wifi-test: 2.3 hiccups a second with it on, none with it off).
///
/// Opt-in, off by default. Once the user agrees, Mirrorcord installs a sudoers rule that lets their account run
/// exactly `ifconfig awdl0 down` and `ifconfig awdl0 up` without a password (macOS asks for the password once, in its
/// own dialog). Then it pauses the radio while mirroring over Wi-Fi, pauses it again if macOS turns it back on, and
/// turns it back on when Wi-Fi mirroring stops, the cable is plugged in, or Mirrorcord quits. A crash leaves it off
/// until the next launch (which turns it back on) or a restart.
final class AirDropRadio {
    static let shared = AirDropRadio()

    static let rulePath = "/etc/sudoers.d/mirrorcord-airdrop-radio"
    private static let wantedKey = "pauseAirDropRadio"
    private static let pausedKey = "airDropRadioPausedByMirrorcord"
    static let offerKey = "airDropRadioOfferAnswered"

    private let queue = DispatchQueue(label: "io.github.az-13.mirrorcord.airdrop", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var active = false   // Wi-Fi mirroring wants it paused (queue only)

    /// The user's choice: pause the radio while mirroring over Wi-Fi.
    var isWanted: Bool {
        get { UserDefaults.standard.bool(forKey: Self.wantedKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.wantedKey)
            queue.async { [self] in
                if !newValue { resumeNow() } else if active { pauseNow() }
            }
        }
    }

    /// After a crash or a forced quit: turn back on a radio this app left off.
    func recoverAtLaunch() {
        guard UserDefaults.standard.bool(forKey: Self.pausedKey) else { return }
        Log.info("AirDrop radio: an earlier run left it paused; turning it back on")
        queue.async { [self] in resumeNow(force: true) }
    }

    /// Wi-Fi mirroring started (true) or stopped (false).
    func setMirroringOverWiFi(_ on: Bool) {
        queue.async { [self] in
            active = on
            if on, isWanted { pauseNow() } else if !on { resumeNow() }
        }
    }

    /// For app quit: back on before the process goes.
    func resumeBeforeQuit() { queue.sync { resumeNow() } }

    // MARK: State of the radio and the rule

    /// True when the radio is up (it carries no traffic while idle, but still takes the Wi-Fi card away).
    static func isUp() -> Bool {
        let out = run("/sbin/ifconfig", ["awdl0"]).output
        guard let flags = out.split(separator: "\n").first else { return false }
        return flags.contains("<UP")
    }

    /// The rule is installed and works for this user: no password needed.
    static func ruleWorks() -> Bool {
        run("/usr/bin/sudo", ["-n", "-l", "/sbin/ifconfig", "awdl0", "down"]).status == 0
    }

    // MARK: Pausing (queue)

    private func pauseNow() {
        guard Self.ruleWorks() else {
            Log.error("AirDrop radio: the permission isn't set up; leaving the radio alone")
            return
        }
        // Already off before: left as it is, and not turned on afterwards (only a radio this app paused is).
        if Self.isUp(), Self.run("/usr/bin/sudo", ["-n", "/sbin/ifconfig", "awdl0", "down"]).status == 0 {
            UserDefaults.standard.set(true, forKey: Self.pausedKey)
            Log.info("AirDrop radio: paused while mirroring over Wi-Fi")
        }
        guard timer == nil else { return }
        // macOS turns it back on now and then (AirDrop opened, a nearby device): pause it again.
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 2, repeating: 2, leeway: .milliseconds(500))
        t.setEventHandler { [weak self] in
            guard let self, self.active, self.isWanted, Self.isUp() else { return }
            if Self.run("/usr/bin/sudo", ["-n", "/sbin/ifconfig", "awdl0", "down"]).status == 0 {
                UserDefaults.standard.set(true, forKey: Self.pausedKey)
                Log.info("AirDrop radio: macOS turned it back on; paused it again")
            }
        }
        timer = t
        t.resume()
    }

    private func resumeNow(force: Bool = false) {
        timer?.cancel()
        timer = nil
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
