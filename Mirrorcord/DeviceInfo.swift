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
    var onUpdate: ((DeviceInfo) -> Void)?
    /// Over Wi-Fi: a lockdown connection to the phone (called on the monitor's queue). nil = USB only.
    var wirelessLockdown: (() -> Lockdown?)?

    private let queue = DispatchQueue(label: "io.github.az-13.mirrorcord.deviceinfo", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var udid: String?
    private var info = DeviceInfo()
    private var haveBasics = false
    private var ticks = 0

    /// Reads the model and settings again at the next poll (after "Show this iPhone when on Wi-Fi" was turned on).
    func refreshBasics() { queue.async { [self] in haveBasics = false } }

    /// Starts watching the device with this UDID (the capture device's unique ID). Safe to call again.
    func start(udid: String) {
        let wanted = RemoteControl.normalize(udid)
        queue.async { [self] in
            guard self.udid != wanted || timer == nil else { return }
            stopOnQueue()
            self.udid = wanted
            info = DeviceInfo()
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

    private func poll() {
        guard let udid else { return }
        ticks += 1
        do {
            let devices = (try? USBMux.listDevices()) ?? []
            let usb = devices.filter { $0.connectionType == "USB" }
            let lockdown: Lockdown
            if let device = usb.first(where: { RemoteControl.normalize($0.udid) == udid }) {
                lockdown = try Lockdown(device: device)
            } else if let wireless = wirelessLockdown?() {
                lockdown = wireless
            } else if let device = usb.first {
                // The capture device's uniqueID does not always match the usbmux UDID (seen on iPad):
                // fall back to the only USB iOS device, like NativeDevice and RemoteControl do.
                lockdown = try Lockdown(device: device)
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
                if !lockdown.link.isWiFi { next.wifiConnections = lockdown.wifiConnectionsEnabled() }
                if let intl = try? lockdown.value(domain: "com.apple.international") as? [String: Any],
                   let id = intl["Locale"] as? String {
                    next.locale = Locale(identifier: id)
                }
                haveBasics = true
            }
            if let battery = try? lockdown.value(domain: "com.apple.mobile.battery") as? [String: Any] {
                next.batteryPercent = battery["BatteryCurrentCapacity"] as? Int
                next.charging = battery["BatteryIsCharging"] as? Bool ?? false
                next.fullyCharged = battery["FullyCharged"] as? Bool ?? false
            }
            if next != info || ticks == 1 {
                if next.productType != info.productType {
                    Log.info("device: \(next.productType ?? "?") (\(next.deviceClass ?? "?")), battery \(next.batteryPercent.map { "\($0)%" } ?? "?")")
                }
                info = next
                DispatchQueue.main.async { [weak self] in self?.onUpdate?(next) }
            }
        } catch {
            if ticks <= 2 { Log.error("device info: \(error.localizedDescription)") }
        }
    }
}
