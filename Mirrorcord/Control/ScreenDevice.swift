import CoreGraphics
import Foundation

/// The device whose screen is in the picture over the cable, as macOS describes it. Its unique ID can be the UDID, but it
/// isn't on every macOS (seen on macOS 26, with an iPhone and with an iPad). So with several devices plugged in, the
/// picture's shape and the name tell which one it is: the clock, the battery and the clicks must be the same device's.
struct ScreenDevice: Equatable {
    var uniqueID: String
    var name: String?
    /// The picture is too long and narrow for an iPad's: it's an iPhone. False until there's a picture, and it doesn't say
    /// much then either: folding iPhones are as wide as iPads.
    var isLong = false

    static func isLong(_ picture: CGSize) -> Bool {
        let short = min(picture.width, picture.height), long = max(picture.width, picture.height)
        return short > 0 && long / short > 1.65   // the longest iPad is 3:2, the shortest other iPhone 16:9
    }

    /// False when the picture can't be this device's.
    func canBe(_ device: USBMux.Device) -> Bool { !isLong || !device.isPad || isExactly(device) }

    private func isExactly(_ device: USBMux.Device) -> Bool { RemoteControl.normalize(device.udid) == RemoteControl.normalize(uniqueID) }

    /// Which of the devices on USB it is; nil when that isn't sure. Can ask the devices for their names, so not on the main
    /// thread.
    func find(among devices: [USBMux.Device], name nameOf: (USBMux.Device) -> String? = DeviceNames.name) -> USBMux.Device? {
        let usb = devices.filter { $0.connectionType == "USB" }
        if let match = usb.first(where: isExactly) { return match }
        let likely = usb.filter(canBe)
        if likely.count == 1 { return likely[0] }
        guard let name = name.map(DeviceNames.plain) else { return nil }
        // One that doesn't say its name could have this one too.
        let named = likely.map { device in (device, nameOf(device).map(DeviceNames.plain)) }.filter { $0.1 == nil || $0.1 == name }
        return named.count == 1 && named[0].1 != nil ? named[0].0 : nil
    }
}

extension USBMux.Device {
    /// From the USB product ID, which is the same for all iPads.
    var isPad: Bool { productID == 0x12AB }
}

/// The names devices on USB were given ("Anna's iPhone"), each asked once while it's plugged in. Never logged.
enum DeviceNames {
    private static let lock = NSLock()
    private static var known: [Int: String] = [:]

    static func name(of device: USBMux.Device) -> String? {
        lock.lock(); let have = known[device.deviceID]; lock.unlock()
        if let have { return have }
        guard let name = Lockdown.name(of: device) else { return nil }
        lock.lock(); known[device.deviceID] = name; lock.unlock()   // usbmuxd gives a new ID each time it's plugged in
        return name
    }

    static func plain(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
