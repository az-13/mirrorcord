// Drives the app's control backend with the same JSON messages the window sends, and times each one.
// Build: swiftc -O -parse-as-library tools/nativecontrol-test/main.swift Mirrorcord/Log.swift Mirrorcord/Control/*.swift \
//          Mirrorcord/Native/*.swift -o build/nativecontrol-test
// Usage: nativecontrol-test [--python] STEP...
//   --python               use the Python touch helper instead (finds it like the app; `-helperDir DIR` picks one)
// Steps, run in order on one connection:
//   display                report rotation (no input)
//   tap:X,Y                a click in the window (0...1 on the picture)
//   swipe:X1,Y1,X2,Y2,S    a drag taking S seconds
//   button:NAME            home / lock / volumeUp / volumeDown
//   type:TEXT              type TEXT (US layout); key:NAME presses backspace / enter / tab / escape / arrows
//   wait:S                 pause S seconds
import Foundation

@main
struct NativeControlTest {
    static func main() async {
        var args = Array(CommandLine.arguments.dropFirst())
        let python = args.first == "--python"
        if python { args.removeFirst() }
        // `-name value` pairs are settings, which UserDefaults reads itself (e.g. -helperDir DIR, -keyboardStreamSettle 0.1).
        var steps: [String] = []
        var i = 0
        while i < args.count {
            if args[i].hasPrefix("-") { i += 2 } else { steps.append(args[i]); i += 1 }
        }
        args = steps
        let control: ControlBackend = python ? TouchHelper() : NativeControl()
        let replies = AsyncStream<(String, Double, [String: Any])> { continuation in
            control.onReply = { kind, ms, reply in continuation.yield((kind, ms, reply)) }
        }
        var iterator = replies.makeAsyncIterator()
        control.onExit = { reason in print("EXIT \(reason)") }
        let t = Date()
        do { try await control.start(udid: nil) } catch { print("FAIL start: \(error.localizedDescription)"); exit(1) }
        print(String(format: "%@ started in %.2fs", python ? "python helper" : "native control", Date().timeIntervalSince(t)))

        func run(_ message: [String: Any], kind: String) async {
            let started = Date()
            control.send(message, kind: kind)
            guard let (k, _, reply) = await iterator.next() else { return }
            print(String(format: "%@ -> %@ in %.0f ms", k, reply.description, Date().timeIntervalSince(started) * 1000))
        }
        for step in args {
            let parts = step.split(separator: ":", maxSplits: 1).map(String.init)
            let value = parts.count > 1 ? parts[1] : ""
            let numbers = value.split(separator: ",").compactMap { Double($0) }
            switch parts[0] {
            case "display": await run(["op": "display"], kind: "display")
            case "tap" where numbers.count == 2:
                await run(["op": "path", "points": [[numbers[0], numbers[1], 0], [numbers[0], numbers[1], 0.05]]], kind: "tap")
            case "swipe" where numbers.count == 5:
                let steps = 12
                let points = (0...steps).map { i -> [Double] in
                    let f = Double(i) / Double(steps)
                    return [numbers[0] + (numbers[2] - numbers[0]) * f, numbers[1] + (numbers[3] - numbers[1]) * f, numbers[4] * f]
                }
                await run(["op": "path", "points": points], kind: "swipe")
            case "button": await run(["op": "button", "name": value], kind: "button")
            case "type": await run(["op": "type", "text": value], kind: "type")
            case "key": await run(["op": "key", "name": value], kind: "key")
            case "wait": try? await Task.sleep(nanoseconds: UInt64((numbers.first ?? 1) * 1e9))
            default: print("skipping unknown step \(step)")
            }
        }
        try? await Task.sleep(nanoseconds: 200_000_000)
        let closing = Date()
        control.stop()
        try? await Task.sleep(nanoseconds: 3_500_000_000)
        print(String(format: "PASS (stopped %.1fs after the last step)", Date().timeIntervalSince(closing)))
    }
}
