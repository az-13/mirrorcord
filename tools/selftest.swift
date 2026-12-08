// Checks Mirrorcord's control code without an iPhone: gesture maths, the W3C actions it sends,
// the HTTP conversation with a WebDriverAgent stand-in (tools/mock_wda.py), and that macOS's usbmuxd answers.
// Run with: tools/selftest.sh
import AppKit
import Foundation

@main
struct SelfTest {
    static var failures = 0

    static func check(_ ok: Bool, _ what: String) {
        print((ok ? "PASS " : "FAIL ") + what)
        if !ok { failures += 1 }
    }

    static func main() async {
        let port = Int(CommandLine.arguments.dropFirst().first ?? "18100") ?? 18100

        // 1. Normalized window position -> iPhone points (iPhone SE: 375 x 667 pt portrait, 667 x 375 landscape).
        let size = CGSize(width: 375, height: 667)
        check(RemoteControl.scale(.tap(x: 0.5, y: 0.5), to: size) == .tap(x: 187.5, y: 333.5), "tap at centre maps to 187.5,333.5")
        check(RemoteControl.scale(.tap(x: 1.2, y: -0.1), to: size) == .tap(x: 375, y: 0), "out-of-range taps are clamped to the screen")
        check(RemoteControl.scale(.tap(x: 0.25, y: 0.75), to: CGSize(width: 667, height: 375)) == .tap(x: 166.75, y: 281.25),
              "landscape mapping uses the rotated size")

        // 2. Drag simplification keeps the ends and the timing, caps the point count.
        let long = (0...200).map { TouchSample(x: 0.5, y: 0.9 - Double($0) * 0.004, t: Double($0) * 0.004) }
        let simple = RemoteControl.simplify(long)
        check(simple.count <= 40, "long drag simplified to \(simple.count) points (<= 40)")
        check(simple.first == long.first && simple.last == long.last, "drag keeps its first and last point")
        check(zip(simple, simple.dropFirst()).allSatisfy { $0.t <= $1.t }, "drag timestamps stay in order")

        // 3. W3C actions payload.
        let tap = WDAClient.w3cPointer(for: .tap(x: 100, y: 200))
        let tapActions = tap["actions"] as? [[String: Any]] ?? []
        check(tapActions.map { $0["type"] as? String ?? "" } == ["pointerMove", "pointerDown", "pause", "pointerUp"],
              "tap = move, down, short pause, up")
        let flick = WDAClient.w3cPointer(for: .drag(path: [TouchSample(x: 10, y: 600, t: 0), TouchSample(x: 10, y: 300, t: 0.05),
                                                            TouchSample(x: 10, y: 100, t: 0.1)]))
        let moves = (flick["actions"] as? [[String: Any]] ?? []).filter { $0["type"] as? String == "pointerMove" }
        check(moves.compactMap { $0["duration"] as? Int } == [0, 50, 50], "flick keeps real timing (0, 50, 50 ms)")

        // 4. Talk to the WebDriverAgent stand-in.
        let client = WDAClient(baseURL: URL(string: "http://127.0.0.1:\(port)")!)
        do {
            let status = try await client.status()
            check(status.iosVersion == "27.0", "GET /status parsed (iOS \(status.iosVersion ?? "nil"))")
            let screen = try await client.openSession()
            check(screen == CGSize(width: 375, height: 667), "session opened, screen \(screen)")
            var times: [Double] = []
            for i in 0..<10 {
                let t0 = CACurrentMediaTime()
                try await client.perform(.tap(x: 20 + Double(i), y: 40))
                times.append((CACurrentMediaTime() - t0) * 1000)
            }
            times.sort()
            check(true, String(format: "10 taps round-trip, median %.1f ms (mock adds 20 ms)", times[5]))
            try await client.type("héllo 👋")
            try await client.press(.volumeUp)
            try await client.appSwitcher()
            try await client.lock()
            check(true, "typing, buttons, app switcher, lock all accepted")
        } catch {
            check(false, "WDA conversation failed: \(error.localizedDescription)")
        }

        // 5. Session recovery: the mock rejects unknown session ids; the client must reopen and retry.
        await client.forgetSessionForTesting()
        do {
            try await client.perform(.tap(x: 1, y: 1))
            check(true, "recovers from an expired session")
        } catch {
            check(false, "session recovery failed: \(error.localizedDescription)")
        }

        // 6. macOS's usbmuxd is reachable (lists 0 devices while the iPhone is away).
        do {
            let devices = try USBMux.listDevices()
            check(true, "usbmuxd answered: \(devices.count) device(s) \(devices.map { "\($0.connectionType)" })")
        } catch {
            check(false, "usbmuxd: \(error.localizedDescription)")
        }

        // 7. Port forwarder binds to loopback and drops connections cleanly when no phone is attached.
        let fwd = PortForwarder(remotePort: 8100) { nil }
        do {
            let p = try fwd.start(preferredPort: 0)
            check(p > 0, "forwarder listening on 127.0.0.1:\(p)")
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(p)/status")!)
            req.timeoutInterval = 2
            do { _ = try await URLSession.shared.data(for: req); check(false, "forwarder without phone should fail") }
            catch { check(true, "forwarder without a phone fails fast (\((error as NSError).code))") }
            fwd.stop()
        } catch {
            check(false, "forwarder: \(error.localizedDescription)")
        }

        print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
        exit(failures == 0 ? 0 : 1)
    }
}
