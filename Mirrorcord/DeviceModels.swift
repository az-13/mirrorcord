import CoreGraphics
import Foundation

/// Which iPhone or iPad is connected, as far as its status bar is concerned: phone or iPad, the screen's size in
/// points, and what sits at the top of the screen.
struct DeviceSpec: Equatable {
    enum Kind: Equatable { case phone, pad }

    /// A phone with a Home button (16:9: SE, 6s to 8 Plus), not Face ID.
    var hasHomeButton: Bool { kind == .phone && screenPoints.height / max(screenPoints.width, 1) < 1.9 }

    /// The screen's real height, in inches: iOS points are about 1/163 inch on 2x phones (and the iPad mini), a little
    /// larger on 3x ones and other iPads.
    func screenHeightInches(productType: String?) -> CGFloat {
        let long = max(screenPoints.width, screenPoints.height)
        let twoX: Set<String> = ["iPhone8,1", "iPhone8,4", "iPhone9,1", "iPhone9,3", "iPhone10,1", "iPhone10,4",
                                 "iPhone11,8", "iPhone12,1", "iPhone12,8", "iPhone14,6"]
        let minis: Set<String> = ["iPad4,4", "iPad4,5", "iPad4,6", "iPad4,7", "iPad4,8", "iPad4,9", "iPad5,1", "iPad5,2", "iPad11,1", "iPad11,2",
                                  "iPad14,1", "iPad14,2", "iPad16,1", "iPad16,2"]
        if kind == .pad { return long / (minis.contains(productType ?? "") ? 163 : 132) }
        return long / (twoX.contains(productType ?? "") || productType == nil && long <= 667 ? 163 : 153.5)
    }

    enum Cutout: Equatable {
        case none
        /// The notch (iPhone X to 14, 16e), its width in screen points.
        case notch(width: CGFloat)
        /// The Dynamic Island (iPhone 14 Pro and later).
        case island
    }

    var kind: Kind
    /// Portrait.
    var screenPoints: CGSize
    var cutout: Cutout = .none
    /// How round the screen's corners are, in points, where its size doesn't tell.
    var cornerRadius: CGFloat?
}

extension DeviceSpec {
    /// The spec for a lockdown ProductType such as "iPhone12,8". Unknown models get a guess from the picture's shape.
    static func lookup(productType: String?, deviceClass: String?, videoSize: CGSize) -> DeviceSpec {
        if let productType, let spec = table[productType] { return spec }
        let isPad = deviceClass == "iPad" || (productType?.hasPrefix("iPad") ?? false)
        return generic(isPad: isPad, videoSize: videoSize)
    }

    /// A best guess from the stream's shape alone.
    static func generic(isPad: Bool, videoSize: CGSize) -> DeviceSpec {
        let short = min(videoSize.width, videoSize.height), long = max(videoSize.width, videoSize.height)
        let pixels = short > 0 ? CGSize(width: short, height: long) : CGSize(width: 1179, height: 2556)
        if isPad { return DeviceSpec(kind: .pad, screenPoints: CGSize(width: pixels.width / 2, height: pixels.height / 2)) }
        if pixels.height / pixels.width < 1.9 {
            // Home button iPhone: 375 points wide, whatever the stream's resolution.
            return DeviceSpec(kind: .phone, screenPoints: CGSize(width: 375, height: 375 * pixels.height / pixels.width))
        }
        return DeviceSpec(kind: .phone, screenPoints: CGSize(width: pixels.width / 3, height: pixels.height / 3), cutout: .island)
    }

    static let table: [String: DeviceSpec] = {
        var t: [String: DeviceSpec] = [:]
        func phone(_ types: [String], _ w: CGFloat, _ h: CGFloat, _ cutout: Cutout = .none) {
            for type in types { t[type] = DeviceSpec(kind: .phone, screenPoints: CGSize(width: w, height: h), cutout: cutout) }
        }
        func pad(_ types: [String], _ w: CGFloat, _ h: CGFloat, corners: CGFloat? = nil) {
            for type in types { t[type] = DeviceSpec(kind: .pad, screenPoints: CGSize(width: w, height: h), cornerRadius: corners) }
        }

        // Home button iPhones: 6, 6s, 7, 8, SE (2nd and 3rd generation); the Plus models; SE (1st generation).
        phone(["iPhone7,2", "iPhone8,1", "iPhone9,1", "iPhone9,3", "iPhone10,1", "iPhone10,4", "iPhone12,8", "iPhone14,6"], 375, 667)
        phone(["iPhone7,1", "iPhone8,2", "iPhone9,2", "iPhone9,4", "iPhone10,2", "iPhone10,5"], 414, 736)
        phone(["iPhone8,4"], 320, 568)

        // Notch: X, XS, 11 Pro; XS Max, 11 Pro Max; XR, 11; 12 and 13 mini; 12, 12 Pro, 12 Pro Max; 13, 13 Pro, 14,
        // 16e; 13 Pro Max, 14 Plus.
        phone(["iPhone10,3", "iPhone10,6", "iPhone11,2", "iPhone12,3"], 375, 812, .notch(width: 209))
        phone(["iPhone11,4", "iPhone11,6", "iPhone12,5"], 414, 896, .notch(width: 209))
        phone(["iPhone11,8", "iPhone12,1"], 414, 896, .notch(width: 230))
        phone(["iPhone13,1"], 375, 812, .notch(width: 226))
        phone(["iPhone14,4"], 375, 812, .notch(width: 180))
        phone(["iPhone13,2", "iPhone13,3"], 390, 844, .notch(width: 210))
        phone(["iPhone13,4"], 428, 926, .notch(width: 210))
        phone(["iPhone14,5", "iPhone14,2", "iPhone14,7", "iPhone17,5"], 390, 844, .notch(width: 162))
        phone(["iPhone14,3", "iPhone14,8"], 428, 926, .notch(width: 162))

        // Dynamic Island: 14 Pro, 15, 15 Pro, 16; 14 Pro Max, 15 Plus, 15 Pro Max, 16 Plus; 16 Pro, 17, 17 Pro;
        // 16 Pro Max, 17 Pro Max; Air.
        phone(["iPhone15,2", "iPhone15,4", "iPhone16,1", "iPhone17,3"], 393, 852, .island)
        phone(["iPhone15,3", "iPhone15,5", "iPhone16,2", "iPhone17,4"], 430, 932, .island)
        phone(["iPhone17,1", "iPhone18,3", "iPhone18,1"], 402, 874, .island)
        phone(["iPhone17,2", "iPhone18,2"], 440, 956, .island)
        phone(["iPhone18,4"], 420, 912, .island)

        // iPads: mini 2 to 5, 9.7-inch; 10.2-inch; 10.5-inch and Air 3; 12.9-inch Pros; mini 6 and A17 Pro; 11-inch
        // Pros; Air 4, 5, M2, M3 (11-inch); iPad 10 and A16 (rounder corners); 13-inch Airs; M4 and M5 Pros.
        pad(["iPad4,4", "iPad4,5", "iPad4,6", "iPad4,7", "iPad4,8", "iPad4,9", "iPad5,1", "iPad5,2", "iPad11,1", "iPad11,2",
             "iPad4,1", "iPad4,2", "iPad4,3", "iPad5,3", "iPad5,4", "iPad6,3", "iPad6,4", "iPad6,11", "iPad6,12",
             "iPad7,5", "iPad7,6"], 768, 1024)
        pad(["iPad7,11", "iPad7,12", "iPad11,6", "iPad11,7", "iPad12,1", "iPad12,2"], 810, 1080)
        pad(["iPad7,3", "iPad7,4", "iPad11,3", "iPad11,4"], 834, 1112)
        pad(["iPad6,7", "iPad6,8", "iPad7,1", "iPad7,2", "iPad8,5", "iPad8,6", "iPad8,7", "iPad8,8", "iPad8,11", "iPad8,12",
             "iPad13,8", "iPad13,9", "iPad13,10", "iPad13,11", "iPad14,5", "iPad14,6", "iPad14,10", "iPad14,11",
             "iPad15,5", "iPad15,6"], 1024, 1366)
        pad(["iPad14,1", "iPad14,2", "iPad16,1", "iPad16,2"], 744, 1133)
        pad(["iPad8,1", "iPad8,2", "iPad8,3", "iPad8,4", "iPad8,9", "iPad8,10", "iPad13,4", "iPad13,5", "iPad13,6",
             "iPad13,7", "iPad14,3", "iPad14,4"], 834, 1194)
        pad(["iPad13,1", "iPad13,2", "iPad13,16", "iPad13,17", "iPad14,8", "iPad14,9", "iPad15,3", "iPad15,4"], 820, 1180)
        pad(["iPad13,18", "iPad13,19", "iPad15,7", "iPad15,8"], 820, 1180, corners: 25)
        pad(["iPad16,3", "iPad16,4", "iPad17,1", "iPad17,2"], 834, 1210)
        pad(["iPad16,5", "iPad16,6", "iPad17,3", "iPad17,4"], 1032, 1376)
        return t
    }()
}

// MARK: - Model names

extension DeviceSpec {
    /// What Apple calls the model, as Settings › General › About says it ("iPhone SE (2nd generation)"): from a lockdown
    /// ProductType such as "iPhone12,8". Unknown iPhones are just "iPhone", and iPads "iPad".
    static func modelName(productType: String?) -> String? {
        guard let productType else { return nil }
        // "(2nd generation)" stays together when a line wraps.
        if let name = modelNames[productType] { return name.replacingOccurrences(of: " generation)", with: "\u{00A0}generation)") }
        if productType.hasPrefix("iPad") { return "iPad" }
        if productType.hasPrefix("iPhone") { return "iPhone" }
        return nil
    }

    private static let modelNames: [String: String] = {
        var t: [String: String] = [:]
        func add(_ name: String, _ types: String...) { for type in types { t[type] = name } }
        add("iPhone 6 Plus", "iPhone7,1"); add("iPhone 6", "iPhone7,2")
        add("iPhone 6s", "iPhone8,1"); add("iPhone 6s Plus", "iPhone8,2"); add("iPhone SE (1st generation)", "iPhone8,4")
        add("iPhone 7", "iPhone9,1", "iPhone9,3"); add("iPhone 7 Plus", "iPhone9,2", "iPhone9,4")
        add("iPhone 8", "iPhone10,1", "iPhone10,4"); add("iPhone 8 Plus", "iPhone10,2", "iPhone10,5")
        add("iPhone X", "iPhone10,3", "iPhone10,6")
        add("iPhone XS", "iPhone11,2"); add("iPhone XS Max", "iPhone11,4", "iPhone11,6"); add("iPhone XR", "iPhone11,8")
        add("iPhone 11", "iPhone12,1"); add("iPhone 11 Pro", "iPhone12,3"); add("iPhone 11 Pro Max", "iPhone12,5")
        add("iPhone SE (2nd generation)", "iPhone12,8"); add("iPhone SE (3rd generation)", "iPhone14,6")
        add("iPhone 12 mini", "iPhone13,1"); add("iPhone 12", "iPhone13,2")
        add("iPhone 12 Pro", "iPhone13,3"); add("iPhone 12 Pro Max", "iPhone13,4")
        add("iPhone 13 Pro", "iPhone14,2"); add("iPhone 13 Pro Max", "iPhone14,3")
        add("iPhone 13 mini", "iPhone14,4"); add("iPhone 13", "iPhone14,5")
        add("iPhone 14", "iPhone14,7"); add("iPhone 14 Plus", "iPhone14,8")
        add("iPhone 14 Pro", "iPhone15,2"); add("iPhone 14 Pro Max", "iPhone15,3")
        add("iPhone 15", "iPhone15,4"); add("iPhone 15 Plus", "iPhone15,5")
        add("iPhone 15 Pro", "iPhone16,1"); add("iPhone 15 Pro Max", "iPhone16,2")
        add("iPhone 16 Pro", "iPhone17,1"); add("iPhone 16 Pro Max", "iPhone17,2")
        add("iPhone 16", "iPhone17,3"); add("iPhone 16 Plus", "iPhone17,4"); add("iPhone 16e", "iPhone17,5")
        add("iPhone 17 Pro", "iPhone18,1"); add("iPhone 17 Pro Max", "iPhone18,2")
        add("iPhone 17", "iPhone18,3"); add("iPhone Air", "iPhone18,4")
        return t
    }()
}

extension DeviceSpec {
    /// What to ask for when nothing is connected: the kind that was connected last, or "iPhone or iPad" before the first.
    static var wanted: String {
        guard let type = UserDefaults.standard.string(forKey: "lastProductType") else { return "iPhone or iPad" }
        return type.hasPrefix("iPad") ? "iPad" : "iPhone"
    }
}

extension String {
    /// The same text for an iPad, when that's what is connected (or was last): "iPhone" becomes "iPad". With an iPhone, or
    /// before any device was seen, it stays as it is. Model names ("iPhone 12 mini"), "iPhone or iPad" and
    /// "this iPhone has iOS 16", which says it about a device that was just asked, are left alone.
    var forDevice: String {
        guard UserDefaults.standard.string(forKey: "lastProductType")?.hasPrefix("iPad") == true else { return self }
        return replacingOccurrences(of: #"\biPhone\b(?! (?:or iPad|has iOS|Mirroring|Air|SE|X|\d))"#, with: "iPad", options: .regularExpression)
    }
}
