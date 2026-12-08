import CoreGraphics
import Foundation
import QuartzCore

/// A point on the iPhone screen, in iOS points for the current orientation, `t` seconds after the touch began.
struct TouchSample: Equatable {
    var x: Double
    var y: Double
    var t: Double
}

enum Gesture: Equatable {
    case tap(x: Double, y: Double)
    case longPress(x: Double, y: Double, seconds: Double)
    /// A finger drag following `path` with its real timing, so flicks keep their speed.
    case drag(path: [TouchSample])
}

enum HardwareButton: String {
    case home, volumeUp, volumeDown
}

/// Talks to WebDriverAgent (Appium's open-source XCUITest server) running on the iPhone.
/// WDA turns these HTTP calls into the same synthesized touches and button presses Xcode UI tests use.
actor WDAClient {
    struct WDAError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    struct Status {
        let iosVersion: String?
        let wdaVersion: String?
    }

    let baseURL: URL
    private let http: URLSession
    private(set) var sessionID: String?
    private(set) var screenSize: CGSize = .zero

    init(baseURL: URL) {
        self.baseURL = baseURL
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.httpMaximumConnectionsPerHost = 2
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.connectionProxyDictionary = [:]   // never route loopback traffic through a proxy
        self.http = URLSession(configuration: config)
    }

    // MARK: Session

    func status(timeout: TimeInterval = 3) async throws -> Status {
        let json = try await call("GET", "/status", timeout: timeout)
        let value = json["value"] as? [String: Any]
        let ios = (value?["os"] as? [String: Any])?["version"] as? String
            ?? (value?["ios"] as? [String: Any])?["version"] as? String
        let build = (value?["build"] as? [String: Any])?["version"] as? String
        return Status(iosVersion: ios, wdaVersion: build)
    }

    /// Opens a WDA session on whatever app is in front (no app is launched) and tunes it for low latency.
    @discardableResult
    func openSession() async throws -> CGSize {
        let caps: [String: Any] = [
            "shouldWaitForQuiescence": false,
            "waitForIdleTimeout": 0,
            "maxTypingFrequency": 60,
            "shouldUseTestManagerForVisibilityDetection": false,
        ]
        let json = try await call("POST", "/session", body: ["capabilities": ["alwaysMatch": caps, "firstMatch": [[:]]]],
                                  timeout: 60)
        let value = json["value"] as? [String: Any]
        guard let sid = (value?["sessionId"] as? String) ?? (json["sessionId"] as? String) else {
            throw WDAError(message: "WebDriverAgent did not return a session")
        }
        sessionID = sid
        // Do not wait for the phone to go idle after each touch; we want the next event to go out immediately.
        _ = try? await call("POST", "/session/\(sid)/appium/settings",
                            body: ["settings": ["waitForIdleTimeout": 0, "animationCoolOffTimeout": 0,
                                                "snapshotMaxDepth": 10]])
        return try await refreshScreenSize()
    }

    @discardableResult
    func refreshScreenSize() async throws -> CGSize {
        let json = try await sessionCall("GET", "/window/size")
        guard let value = json["value"] as? [String: Any],
              let w = (value["width"] as? NSNumber)?.doubleValue,
              let h = (value["height"] as? NSNumber)?.doubleValue, w > 0, h > 0 else {
            throw WDAError(message: "WebDriverAgent did not report the screen size")
        }
        screenSize = CGSize(width: w, height: h)
        return screenSize
    }

    // MARK: Input

    func perform(_ gesture: Gesture) async throws {
        _ = try await sessionCall("POST", "/actions", body: ["actions": [Self.w3cPointer(for: gesture)]])
    }

    func type(_ text: String) async throws {
        _ = try await sessionCall("POST", "/wda/keys", body: ["value": text.map { String($0) }])
    }

    func press(_ button: HardwareButton) async throws {
        _ = try await sessionCall("POST", "/wda/pressButton", body: ["name": button.rawValue])
    }

    /// Double-click Home (iPhones with a Home button). Two raw HID presses are sent back to back so iOS
    /// sees a double click; WDA's normal pressButton waits too long between presses.
    func appSwitcher() async throws {
        let press: [String: Any] = ["page": 0x0C, "usage": 0x40, "duration": 0.05]   // Consumer page, Menu = Home
        do {
            _ = try await sessionCall("POST", "/wda/performIoHidEvent", body: press)
            _ = try await sessionCall("POST", "/wda/performIoHidEvent", body: press)
        } catch {
            // Older WDA builds lack performIoHidEvent: fall back to two quick Home presses.
            try await self.press(.home)
            try await self.press(.home)
        }
    }

    func lock() async throws {
        _ = try await sessionCall("POST", "/wda/lock")
    }

    func unlock() async throws {
        _ = try await sessionCall("POST", "/wda/unlock")
    }

    /// Test hook (tools/selftest.swift): pretend our session expired on the phone.
    func forgetSessionForTesting() { sessionID = "EXPIRED" }

    // MARK: W3C actions

    static func w3cPointer(for gesture: Gesture) -> [String: Any] {
        func ms(_ seconds: Double) -> Int { max(0, Int((seconds * 1000).rounded())) }
        func r(_ v: Double) -> Double { (v * 10).rounded() / 10 }
        var actions: [[String: Any]] = []
        switch gesture {
        case let .tap(x, y):
            actions = [
                ["type": "pointerMove", "duration": 0, "x": r(x), "y": r(y)],
                ["type": "pointerDown", "button": 0],
                ["type": "pause", "duration": 40],
                ["type": "pointerUp", "button": 0],
            ]
        case let .longPress(x, y, seconds):
            actions = [
                ["type": "pointerMove", "duration": 0, "x": r(x), "y": r(y)],
                ["type": "pointerDown", "button": 0],
                ["type": "pause", "duration": ms(seconds)],
                ["type": "pointerUp", "button": 0],
            ]
        case let .drag(path):
            guard let first = path.first else { break }
            actions.append(["type": "pointerMove", "duration": 0, "x": r(first.x), "y": r(first.y)])
            actions.append(["type": "pointerDown", "button": 0])
            var previousT = first.t
            for sample in path.dropFirst() {
                actions.append(["type": "pointerMove", "duration": ms(sample.t - previousT), "x": r(sample.x), "y": r(sample.y)])
                previousT = sample.t
            }
            actions.append(["type": "pointerUp", "button": 0])
        }
        return ["type": "pointer", "id": "finger1", "parameters": ["pointerType": "touch"], "actions": actions]
    }

    // MARK: HTTP

    private func sessionCall(_ method: String, _ path: String, body: [String: Any]? = nil) async throws -> [String: Any] {
        if sessionID == nil { try await openSession() }
        do {
            return try await call(method, "/session/\(sessionID!)" + path, body: body)
        } catch let error as WDAError where error.message.contains("invalid session") || error.message.contains("Session does not exist") {
            // WDA restarted or the session timed out: open a new one and retry once.
            sessionID = nil
            try await openSession()
            return try await call(method, "/session/\(sessionID!)" + path, body: body)
        }
    }

    private func call(_ method: String, _ path: String, body: [String: Any]? = nil,
                      timeout: TimeInterval = 30) async throws -> [String: Any] {
        var request = URLRequest(url: baseURL.appendingPathComponent(String(path.dropFirst())))
        request.httpMethod = method
        request.timeoutInterval = timeout
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        } else if method == "POST" {
            request.httpBody = Data("{}".utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await http.data(for: request)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if let value = json["value"] as? [String: Any], let error = value["error"] as? String {
            let message = value["message"] as? String ?? ""
            throw WDAError(message: "\(error): \(message)")
        }
        guard (200..<300).contains(code) else {
            throw WDAError(message: "HTTP \(code) for \(method) \(path)")
        }
        return json
    }
}
