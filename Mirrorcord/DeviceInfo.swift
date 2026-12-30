import Foundation

/// What the window needs to know about the connected iPhone or iPad beyond its picture: which model it is (where its
/// status bar is), and its real clock and battery (iOS shows 9:41 and a full battery in the captured picture).
struct DeviceInfo: Equatable {
    var productType: String?
    /// iOS version, such as "27.0".
    var productVersion: String?
    var deviceClass: String?
    var timeZone: TimeZone = .current
    var uses24HourClock = false
    var locale = Locale.current
    /// The device's language, such as "en" or "zh-Hans".
    var language: String?
    /// The phone's clock minus the Mac's, in seconds.
    var clockOffset: TimeInterval = 0
    /// "Show this iPhone when on Wi-Fi": Wi-Fi mirroring needs it. nil until known.
    var wifiConnections: Bool?
    var batteryPercent: Int?
    var charging = false
    var fullyCharged = false
}

/// Reads model, clock settings and battery from lockdown (no Developer Mode needed, nothing changed on the device),
/// then the battery again every 5 seconds. Callbacks arrive on the main queue.
final class DeviceInfoMonitor {
    /// nil: another device now, and nothing is known about it yet.
    var onUpdate: ((DeviceInfo?) -> Void)?
    /// Over Wi-Fi: a lockdown connection to the phone (called on the monitor's queue). nil = USB only.
    var wirelessLockdown: (() -> Lockdown?)?

    private let queue = DispatchQueue(label: "io.github.az-13.mirrorcord.deviceinfo", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var udid: String?
    private var screen: ScreenDevice?
    /// The device on screen once it's found: from then on it's that one, whatever else is plugged in.
    private var resolved: USBMux.Device?
    private var info = DeviceInfo()
    private var haveBasics = false
    private var ticks = 0

    /// Reads the model and settings again at the next poll (after "Show this iPhone when on Wi-Fi" was turned on).
    func refreshBasics() { queue.async { [self] in haveBasics = false } }

    /// Starts watching the device whose screen is captured, once it's clear which one that is. Safe to call again.
    func start(screen: ScreenDevice) { start(udid: screen.uniqueID, screen: screen) }

    /// Starts watching the device with this UDID. Safe to call again.
    func start(udid: String) { start(udid: udid, screen: nil) }

    private func start(udid: String, screen: ScreenDevice?) {
        let wanted = RemoteControl.normalize(udid)
        queue.async { [self] in
            if self.udid == wanted, timer != nil, let screen, self.screen != nil, resolved.map(screen.canBe) ?? true {
                // The same one, and now there's a picture as well, which can tell which of several devices it is.
                self.screen = screen
                if resolved == nil { poll() }
                return
            }
            guard self.udid != wanted || self.screen != screen || timer == nil else { return }
            stopOnQueue()
            self.udid = wanted
            self.screen = screen
            resolved = nil
            info = DeviceInfo()
            DispatchQueue.main.async { [weak self] in self?.onUpdate?(nil) }   // the last device's no longer holds
            haveBasics = false
            ticks = 0
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now(), repeating: 5, leeway: .seconds(1))
            t.setEventHandler { [weak self] in self?.poll() }
            timer = t
            t.resume()
        }
    }

    func stop() { queue.async { [self] in stopOnQueue() } }

    private func stopOnQueue() {
        timer?.cancel()
        timer = nil
        udid = nil
    }

    /// Whether iOS shows the battery as charging. On a slow port the level may not rise: then BatteryIsCharging is false,
    /// though iOS still shows the bolt.
    static func charging(_ battery: [String: Any]) -> Bool {
        battery["BatteryIsCharging"] as? Bool == true
            || battery["ExternalConnected"] as? Bool == true && battery["ExternalChargeCapable"] as? Bool == true
    }

    private func poll() {
        guard let udid else { return }
        ticks += 1
        do {
            let devices = (try? USBMux.listDevices()) ?? []
            let lockdown: Lockdown
            if let screen, resolved == nil {
                resolved = screen.find(among: devices)
                if resolved == nil, ticks == 1 { Log.info("device info: \(devices.count) devices, and none is surely the one on screen") }
            }
            // The screen's own ID is no use here when it isn't a UDID: then it's better to know nothing than another device's.
            let wanted = RemoteControl.normalize(resolved?.udid ?? udid)
            if let device = devices.first(where: { RemoteControl.normalize($0.udid) == wanted && $0.connectionType == "USB" }) {
                lockdown = try Lockdown(device: device)
            } else if let wireless = wirelessLockdown?() {
                lockdown = wireless
            } else {
                return
            }
            defer { lockdown.close() }
            var next = info
            // Model and clock settings: at the start, then every 5 minutes (time zone or 24-hour setting may change).
            if !haveBasics || ticks % 60 == 0 {
                if let root = try lockdown.value() as? [String: Any] {
                    next.productType = root["ProductType"] as? String
                    next.productVersion = root["ProductVersion"] as? String
                    next.deviceClass = root["DeviceClass"] as? String
                    if let zone = (root["TimeZone"] as? String).flatMap(TimeZone.init(identifier:)) { next.timeZone = zone }
                    next.uses24HourClock = root["Uses24HourClock"] as? Bool ?? false
                    if let phoneNow = root["TimeIntervalSince1970"] as? Double {
                        let offset = phoneNow - Date().timeIntervalSince1970
                        next.clockOffset = abs(offset) > 2 ? offset : 0
                    }
                }
                if !lockdown.link.isWiFi { next.wifiConnections = try? lockdown.wifiConnectionsEnabled() }
                if let intl = try? lockdown.value(domain: "com.apple.international") as? [String: Any] {
                    if let id = intl["Locale"] as? String { next.locale = Locale(identifier: id) }
                    next.language = intl["Language"] as? String
                }
                haveBasics = true
            } else if let uses24 = (try? lockdown.value(key: "Uses24HourClock")) as? Bool {
                next.uses24HourClock = uses24
            }
            if let battery = try? lockdown.value(domain: "com.apple.mobile.battery") as? [String: Any] {
                next.batteryPercent = battery["BatteryCurrentCapacity"] as? Int
                next.charging = Self.charging(battery)
                next.fullyCharged = battery["FullyCharged"] as? Bool ?? false
                if ticks == 1 || next.charging != info.charging {
                    Log.info("battery: " + ["BatteryIsCharging", "ExternalConnected", "ExternalChargeCapable", "FullyCharged"]
                        .map { "\($0) \(battery[$0] ?? "-")" }.joined(separator: ", "))
                }
            }
            if next != info || ticks == 1 {
                if next.productType != info.productType {
                    Log.info("device: \(next.productType ?? "?") (\(next.deviceClass ?? "?")), battery \(next.batteryPercent.map { "\($0)%" } ?? "?"), \(next.locale.identifier), 24-hour \(next.uses24HourClock)")
                }
                info = next
                DispatchQueue.main.async { [weak self] in self?.onUpdate?(next) }
            }
        } catch {
            if ticks <= 2 { Log.error("device info: \(error.localizedDescription)") }
        }
    }
}
