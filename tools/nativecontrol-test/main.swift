// Drives NativeControl (the app's control backend) with the same JSON messages the window sends.
// Build: swiftc -O -parse-as-library tools/nativecontrol-test/main.swift Pocketpane/Log.swift Pocketpane/Control/*.swift \
//          Pocketpane/Native/*.swift -o build/nativecontrol-test
// Usage: nativecontrol-test display            connect, report rotation; no input
//        nativecontrol-test tap X Y            connect, tap (as a click in the window), report
//        nativecontrol-test button NAME        connect, press a button
import Foundation

@main
struct NativeControlTest {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        let control = NativeControl()
        let replies = AsyncStream<(String, Double, [String: Any])> { continuation in
            control.onReply = { kind, ms, reply in continuation.yield((kind, ms, reply)) }
        }
        var iterator = replies.makeAsyncIterator()
        control.onExit = { reason in print("EXIT \(reason)") }
        let t = Date()
        do { try await control.start(udid: nil) } catch { print("FAIL start: \(error.localizedDescription)"); exit(1) }
        print(String(format: "started in %.2fs", Date().timeIntervalSince(t)))

        func run(_ message: [String: Any], kind: String) async -> [String: Any] {
            control.send(message, kind: kind)
            guard let (k, ms, reply) = await iterator.next() else { return [:] }
            print(String(format: "%@ -> %@ in %.1f ms", k, reply.description, ms))
            return reply
        }
        _ = await run(["op": "display"], kind: "display")
        switch args.first {
        case "tap" where args.count == 3:
            let x = Double(args[1])!, y = Double(args[2])!
            _ = await run(["op": "path", "points": [[x, y, 0], [x, y, 0.05]]], kind: "tap")
        case "button" where args.count == 2:
            _ = await run(["op": "button", "name": args[1]], kind: "button")
        default:
            break
        }
        try? await Task.sleep(nanoseconds: 200_000_000)
        control.stop()
        try? await Task.sleep(nanoseconds: 300_000_000)
        print("PASS")
    }
}
