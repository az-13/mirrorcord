import CryptoKit
import Foundation

/// Apple's developer disk image: it carries the services touch control uses (dtuhidd's Indigo HID and friends), and the
/// iPhone forgets it on every restart. Loading it is what Xcode does too: get a ticket for this iPhone from Apple's
/// signing server, then hand the image and the ticket to the iPhone, which checks the ticket.
///
/// The image is Xcode's own, from the public mirror pymobiledevice3 uses (github.com/doronz88/DeveloperDiskImage), cached
/// in Application Support. Every file is checked against the SHA-384 digest its build manifest gives for it.
///
/// iOS 27 and later take the image as a "cryptex" through cryptexd; iOS 17 to 26 through the image mounter.
enum DeveloperImage {
    typealias Status = (String) -> Void

    /// Held while the image is being loaded, over the cable or Wi-Fi. Turning control off and on, or switching between the
    /// two, starts anew while the last load still runs, and the new one would take the image the last one just loaded for
    /// another app's, and unload it.
    static let loading = NSLock()

    static let mirror = "https://raw.githubusercontent.com/doronz88/DeveloperDiskImage/main/PersonalizedImages/"

    /// Loads the image onto the iPhone. `status` gets short progress lines for the person waiting. `dryRun` (for
    /// testing) does everything up to Apple's ticket and changes nothing on the iPhone. `reconnect` opens the iPhone
    /// again when the connection to it was lost on the way (`device` stays the caller's to close).
    static func mount(_ device: NativeDevice, dryRun: Bool = false, reconnect: (() throws -> NativeDevice)? = nil,
                      status: Status = { _ in }) throws {
        // First connects sometimes stall: right after the iPhone is trusted, just after Developer Mode is toggled, or
        // while it's locked, the image mounter (or cryptexd, on iOS 27) can go quiet and never answer. Waiting for either
        // is bounded, so a stall throws here instead of hanging the connection forever, and most clear on their own with
        // one reconnect-and-retry. A real problem (Developer Mode off, no image for this model, another app's
        // image stuck) isn't a stall, so it's thrown straight through without a pointless second wait.
        var device = device
        var reopened: NativeDevice?
        defer { reopened?.close() }
        var sentCryptex = false
        for attempt in 1...2 {
            do {
                if device.tunnel.isClosed, let reconnect {
                    reopened?.close()
                    device = try reconnect()
                    reopened = device
                }
                let version = try device.lockdown.value(key: "ProductVersion") as? String ?? "?"
                guard let major = version.split(separator: ".").first.flatMap({ Int($0) }) else {
                    throw NativeError("the iPhone didn't say which iOS it has")
                }
                let features = device.discovery.features(of: Cryptexd.serviceName)
                let useCryptex = major >= 27 && device.has(Cryptexd.serviceName) && (features.isEmpty || features.contains("CryptexInstall"))
                Log.info("developer image: iOS \(version), through \(useCryptex ? "cryptexd" : "the image mounter"), attempt \(attempt)")
                if useCryptex { try mountCryptex(device, dryRun: dryRun, sent: &sentCryptex, status: status) }
                else { try mountPersonalizedImage(device, dryRun: dryRun, status: status) }
                return
            } catch {
                guard isTransientStall(error) else { throw error }
                guard attempt < 2 else {
                    Log.error("developer image: stalled again (\(error.localizedDescription))")
                    throw NativeError("the iPhone doesn't answer while the developer tools are loading. If this goes on, restart it",
                                      stalled: true)
                }
                Log.info("developer image: mount attempt \(attempt) stalled (\(error.localizedDescription)); reconnecting and retrying")
                status("The iPhone was busy; loading the developer tools again…")
                Thread.sleep(forTimeInterval: 2)
            }
        }
    }

    /// A mount failure worth one automatic retry: the iPhone went quiet or dropped the mounter connection (a busy
    /// first connect), as opposed to a definite problem the user has to fix.
    private static func isTransientStall(_ error: Error) -> Bool {
        guard let error = error as? NativeError else { return false }
        return error.stalled || error.message.contains("the connection closed")
    }

    /// Whether the cryptex is there although installing it failed: a busy iPhone can finish after it stopped answering.
    private static func arrivedLate(_ cryptexd: Cryptexd, after error: Error, status: Status) -> Bool {
        let stalled = isTransientStall(error)
        if stalled { status("The iPhone is still busy; waiting for it…") }
        let until = Date().addingTimeInterval(stalled ? 30 : 0)
        while true {
            if let version = try? cryptexd.installedDDI() {
                Log.info("developer image: the \(version) cryptex did get installed (\(error.localizedDescription))")
                return true
            }
            guard Date() < until, !cryptexd.isDisconnected else { return false }
            Thread.sleep(forTimeInterval: 2)
        }
    }

    // MARK: iOS 27 and later: a cryptex

    static let cryptexFolder = "Xcode_iOS_DDI_Cryptex"
    /// Manifest entry -> the file the mirror publishes it as.
    static let cryptexFiles = [
        "Cryptex1,GenericDmg": "Image.dmg",
        "Cryptex1,GenericTrustCache": "Image.dmg.trustcache",
        "Cryptex1,CryptexInfoPlist": "Image.dmg.cryptex_info",
        "Cryptex1,GenericVolume": "Image.dmg.root_hash",
    ]

    /// `sent`: whether the image went to the iPhone, in this attempt or the one before.
    private static func mountCryptex(_ device: NativeDevice, dryRun: Bool, sent: inout Bool, status: Status) throws {
        let cryptexd = Cryptexd(device)
        let installed = try cryptexd.installedDDI()
        if sent, let installed {
            Log.info("developer image: the \(installed) cryptex did get installed, only late")
            return
        }
        let mounted = try isMountedByImageMounter(device)
        if dryRun {
            status("dry run: cryptex \(installed ?? "not installed"), \(mounted ? "mounted" : "not mounted")")
        } else {
            if mounted {
                let mounter = try ImageMounter(device.lockdown)
                defer { mounter.close() }
                try unmountForeignImage(mounter, status: status)
            }
            if let installed {
                // Installed but not mounted (its image was unmounted): installing over it fails, so it goes first.
                Log.info("developer image: the \(installed) cryptex is installed but not mounted; reinstalling it")
                try cryptexd.uninstall(Cryptexd.ddiIdentifier)
            }
        }

        let files = try fetch(folder: cryptexFolder, payloads: Array(cryptexFiles.values), status: status) { manifest in
            try cryptexIdentity(manifest)
        }
        let identity = files.identity
        func payload(_ key: String) throws -> Data { try files.data(cryptexFiles[key]!) }

        let chip = try cryptexd.personalizationIdentifiers()
        guard let handle = number(identity["Cryptex1,NonceDomain"]) else { throw NativeError("developer image: no nonce domain in the manifest") }
        let nonce = try cryptexd.nonce(handle: handle)
        guard let chipID = chip["img4_chip_chip"]?.uint, let ecid = chip["img4_chip_ecid"]?.uint else {
            throw NativeError("developer image: the iPhone didn't give its chip identifiers")
        }

        status("Asking Apple to sign the developer tools for this iPhone…")
        var tags: [String: Any] = [
            "@Cryptex1,Ticket": true,
            "Cryptex1,ChipID": Int(number(identity["Cryptex1,ChipID"]) ?? 0),
            "Cryptex1,Type": identity["Cryptex1,Type"] ?? 0,
            "Cryptex1,SubType": identity["Cryptex1,SubType"] ?? 0,
            "Cryptex1,ProductClass": Int(number(identity["Cryptex1,ProductClass"]) ?? 0),
            "Cryptex1,UseProductClass": identity["Cryptex1,UseProductClass"] ?? true,
            "Cryptex1,NonceDomain": identity["Cryptex1,NonceDomain"] ?? 0,
            "Cryptex1,Version": identity["Cryptex1,Version"] ?? "",
            "Cryptex1,PreauthorizationVersion": identity["Cryptex1,PreauthorizationVersion"] ?? "",
            "Cryptex1,Nonce": nonce,
            "Cryptex1,ProductionMode": flag(chip["img4_chip_cpro"]),
            "Cryptex1,UDID": bigEndian(chipID) + bigEndian(ecid),
            "Cryptex1,UniqueTagList": Data(),
        ]
        // Each personalized component contributes only its digest; the shared disk image itself isn't personalized.
        for (key, value) in identity["Manifest"] as? [String: Any] ?? [:] where key.hasPrefix("Cryptex1,") {
            guard let entry = value as? [String: Any], (entry["Info"] as? [String: Any])?["Personalize"] as? Bool == true,
                  let digest = entry["Digest"] else { continue }
            tags[key] = ["Digest": digest]
        }
        let response = try TSS.sign(tags)
        guard let ticket = response["Cryptex1,Ticket"] as? Data ?? response["ApImg4Ticket"] as? Data else {
            throw NativeError("Apple's signing server sent no ticket")
        }
        if dryRun { status("dry run: Apple signed a \(ticket.count)-byte ticket; nothing sent to the iPhone"); return }

        status("Loading Apple's developer tools onto the iPhone…")
        let properties: XPC = .dict([
            ("Cryptex1,UseProductClass", .bool(identity["Cryptex1,UseProductClass"] as? Bool ?? true)),
            ("MountedCryptex", .bool(false)),
            ("Cryptex1,SubType", .uint64(number(identity["Cryptex1,SubType"]) ?? 0)),     // uint64, or cryptexd rejects it
            ("Cryptex1,NonceDomain", .uint64(handle)),
            ("Cryptex1,Version", .string(identity["Cryptex1,Version"] as? String ?? "")),
            ("Cryptex1,PreauthVersion", .string(identity["Cryptex1,PreauthorizationVersion"] as? String ?? "")),
        ])
        let image = try payload("Cryptex1,GenericDmg"), trustCache = try payload("Cryptex1,GenericTrustCache")
        let info = try payload("Cryptex1,CryptexInfoPlist"), volumeHash = try payload("Cryptex1,GenericVolume")
        if sent, try cryptexd.installedDDI() != nil { return }   // the first one arrived in the meantime
        sent = true
        do {
            try cryptexd.install(image: image, trustCache: trustCache, ticket: ticket, info: info, volumeHash: volumeHash,
                                 properties: properties)
        } catch {
            guard arrivedLate(cryptexd, after: error, status: status) else { throw error }
            return
        }
        guard try cryptexd.installedDDI() != nil else {
            throw NativeError("the iPhone accepted the developer tools but doesn't list them")
        }
    }

    /// The one build identity that describes the cryptex (the manifest has ~140, one per device for older iOS).
    static func cryptexIdentity(_ manifest: [String: Any]) throws -> [String: Any] {
        let identities = manifest["BuildIdentities"] as? [[String: Any]] ?? []
        guard let identity = identities.first(where: {
            (($0["Info"] as? [String: Any])?["Variant"] as? String ?? "").hasSuffix("Developer Disk Image Cryptex")
        }) else { throw NativeError("developer image: the manifest has no cryptex") }
        return identity
    }

    // MARK: iOS 17 to 26: the image mounter

    static let personalizedFolder = "Xcode_iOS_DDI_Personalized"

    private static func mountPersonalizedImage(_ device: NativeDevice, dryRun: Bool, status: Status) throws {
        let mounter = try ImageMounter(device.lockdown)
        defer { mounter.close() }
        if try mounter.isMounted("Personalized"), !dryRun {
            try unmountForeignImage(mounter, status: status)
            try mounter.reconnect()
        }
        guard let ids = try mounter.request(["Command": "QueryPersonalizationIdentifiers"])["PersonalizationIdentifiers"] as? [String: Any],
              let board = number(ids["BoardId"]), let chip = number(ids["ChipID"]) else {
            throw NativeError("developer image: the iPhone didn't give its board identifiers")
        }
        let files = try fetch(folder: personalizedFolder, payloads: ["Image.dmg", "Image.dmg.trustcache"], status: status) { manifest in
            let identities = manifest["BuildIdentities"] as? [[String: Any]] ?? []
            guard let identity = identities.first(where: { number($0["ApBoardID"]) == board && number($0["ApChipID"]) == chip }) else {
                throw NativeError("Apple's developer tools have no entry for this iPhone model")
            }
            return identity
        }
        let image = try files.data("Image.dmg")
        let trustCache = try files.data("Image.dmg.trustcache")

        // The iPhone may still hold a ticket for this image; asking for a missing one makes it hang up.
        var ticket: Data?
        do {
            let digest = Data(SHA384.hash(data: image))
            ticket = try mounter.request(["Command": "QueryPersonalizationManifest", "PersonalizedImageType": "DeveloperDiskImage",
                                          "ImageType": "DeveloperDiskImage", "ImageSignature": digest])["ImageSignature"] as? Data
        } catch {}
        if ticket == nil {
            try mounter.reconnect()
            guard let nonce = try mounter.request(["Command": "QueryNonce", "PersonalizedImageType": "DeveloperDiskImage"])["PersonalizationNonce"] as? Data,
                  let ecid = number(try device.lockdown.value(key: "UniqueChipID")) else {
                throw NativeError("developer image: the iPhone didn't give its nonce")
            }
            status("Asking Apple to sign the developer tools for this iPhone…")
            ticket = try signPersonalizedImage(identity: files.identity, ids: ids, board: board, chip: chip, ecid: ecid, nonce: nonce)
        }
        guard let ticket else { throw NativeError("Apple's signing server sent no ticket") }
        if dryRun { status("dry run: got a \(ticket.count)-byte ticket; nothing sent to the iPhone"); return }

        status("Loading Apple's developer tools onto the iPhone…")
        let ack = try mounter.request(["Command": "ReceiveBytes", "ImageType": "Personalized", "ImageSize": image.count, "ImageSignature": ticket])
        guard ack["Status"] as? String == "ReceiveBytesAck" else { throw NativeError("the iPhone refused the developer tools: \(ack)") }
        Log.info("developer image: sending \(image.count) bytes")
        try mounter.send(image)
        Log.info("developer image: sent, waiting for the iPhone to confirm")
        let received = try mounter.receive()
        guard received["Status"] as? String == "Complete" else { throw NativeError("the iPhone didn't take the developer tools: \(received)") }
        Log.info("developer image: the iPhone has it; mounting")
        let mounted = try mounter.request(["Command": "MountImage", "ImageType": "Personalized", "ImageSignature": ticket, "ImageTrustCache": trustCache])
        guard mounted["Status"] as? String == "Complete" else {
            let detail = mounted["DetailedError"] as? String ?? "\(mounted)"
            if detail.contains("Developer mode is not enabled") { throw NativeError("DEVMODE Developer Mode is off on the iPhone") }
            throw NativeError("the iPhone couldn't load the developer tools: \(detail)")
        }
    }

    private static func signPersonalizedImage(identity: [String: Any], ids: [String: Any], board: UInt64, chip: UInt64,
                                              ecid: UInt64, nonce: Data) throws -> Data? {
        var tags: [String: Any] = [:]
        for (key, value) in ids where key.hasPrefix("Ap,") { tags[key] = value }
        tags.merge([
            "@ApImg4Ticket": true, "@BBTicket": true,
            "ApBoardID": Int(board), "ApChipID": Int(chip), "ApECID": Int(bitPattern: UInt(ecid)), "ApNonce": nonce,
            "ApProductionMode": true, "ApSecurityDomain": 1, "ApSecurityMode": true,
            "SepNonce": Data(count: 20), "UID_MODE": false,
        ]) { $1 }
        let parameters: [String: Any] = ["ApProductionMode": true, "ApSecurityDomain": 1, "ApSecurityMode": true, "ApSupportsImg4": true]
        let manifest = identity["Manifest"] as? [String: Any] ?? [:]
        // As in pymobiledevice3 and idevicerestore: the trust cache's rules are applied to every entry.
        let rules = ((manifest["LoadableTrustCache"] as? [String: Any])?["Info"] as? [String: Any])?["RestoreRequestRules"] as? [[String: Any]] ?? []
        for (key, value) in manifest {
            guard var entry = value as? [String: Any], entry["Info"] != nil, entry["Trusted"] as? Bool == true else { continue }
            entry.removeValue(forKey: "Info")
            if !rules.isEmpty { entry = applyRestoreRequestRules(entry, parameters: parameters, rules: rules) }
            if entry["Digest"] == nil { entry["Digest"] = Data() }
            tags[key] = entry
        }
        return try TSS.sign(tags)["ApImg4Ticket"] as? Data
    }

    static func applyRestoreRequestRules(_ entry: [String: Any], parameters: [String: Any], rules: [[String: Any]]) -> [String: Any] {
        var entry = entry
        for rule in rules {
            var fulfilled = true
            for (key, value) in rule["Conditions"] as? [String: Any] ?? [:] {
                let actual: Any?
                switch key {
                case "ApRawProductionMode", "ApCurrentProductionMode": actual = parameters["ApProductionMode"]
                case "ApRawSecurityMode": actual = parameters["ApSecurityMode"]
                case "ApRequiresImage4": actual = parameters["ApSupportsImg4"]
                case "ApDemotionPolicyOverride": actual = parameters["DemotionPolicy"]
                case "ApInRomDFU": actual = parameters["ApInRomDFU"]
                default: actual = nil
                }
                guard let actual, (actual as? NSNumber)?.boolValue ?? true, (value as AnyObject).isEqual(actual) else { fulfilled = false; break }
            }
            guard fulfilled else { continue }
            for (key, value) in rule["Actions"] as? [String: Any] ?? [:] where (value as? Int) != 255 {
                entry[key] = value
            }
        }
        return entry
    }

    /// A developer image is loaded, yet the iPhone doesn't offer touch input (Mirrorcord only loads one when it's
    /// missing). That happens when another tool, such as i4Tools or 3uTools, loaded an image of its own that lacks the
    /// touch service. It's taken out so Apple's current image can go in; until 1.2.2 this asked for a restart.
    private static func unmountForeignImage(_ mounter: ImageMounter, status: Status) throws {
        let path = (try? mounter.mountPaths("Personalized"))?.first ?? "/System/Developer"
        Log.info("developer image: an image is loaded at \(path) but touch input is missing (another tool's?); unloading it")
        status("Replacing developer tools another app loaded…")
        do {
            try mounter.unmount("Personalized", at: path)
        } catch {
            Log.info("developer image: couldn't unload it: \(error)")
            throw NativeError("another app's developer tools are loaded and the iPhone wouldn't unload them. Restart the iPhone and try again")
        }
        if try mounter.isMounted("Personalized") {
            throw NativeError("another app's developer tools are still loaded. Restart the iPhone and try again")
        }
        Log.info("developer image: unloaded the other image")
    }

    private static func isMountedByImageMounter(_ device: NativeDevice) throws -> Bool {
        let mounter = try ImageMounter(device.lockdown)
        defer { mounter.close() }
        return try mounter.isMounted("Personalized")
    }

    // MARK: Files

    struct Files {
        let directory: URL
        let identity: [String: Any]
        func data(_ name: String) throws -> Data { try Data(contentsOf: directory.appendingPathComponent(name)) }
    }

    static var cacheRoot: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Mirrorcord/DeveloperDiskImage", isDirectory: true)
    }

    /// The image's files, downloaded when missing or when the mirror has a newer build, each checked against its
    /// manifest digest. Without a network the cached copy is used.
    static func fetch(folder: String, payloads: [String], status: Status,
                      identity pick: ([String: Any]) throws -> [String: Any]) throws -> Files {
        let directory = cacheRoot.appendingPathComponent(folder, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let manifestURL = directory.appendingPathComponent("BuildManifest.plist")
        let cachedManifest = try? Data(contentsOf: manifestURL)

        var manifestData: Data
        do {
            manifestData = try HTTP.get(URL(string: mirror + folder + "/BuildManifest.plist")!)
        } catch {
            guard let cachedManifest else { throw NativeError("couldn't download Apple's developer tools: \(error.localizedDescription)") }
            Log.info("developer image: offline (\(error.localizedDescription)); using the cached copy")
            manifestData = cachedManifest
        }
        guard let manifest = try PropertyListSerialization.propertyList(from: manifestData, format: nil) as? [String: Any] else {
            throw NativeError("developer image: the build manifest is unreadable")
        }
        let identity = try pick(manifest)

        // name -> SHA-384 from the manifest
        var digests: [String: Data] = [:]
        for case let entry as [String: Any] in (identity["Manifest"] as? [String: Any] ?? [:]).values {
            if let path = (entry["Info"] as? [String: Any])?["Path"] as? String, payloads.contains(path),
               let digest = entry["Digest"] as? Data, digest.count == 48 {
                digests[path] = digest
            }
        }
        for name in payloads {
            let url = directory.appendingPathComponent(name)
            let expected = digests[name]
            if let cached = try? Data(contentsOf: url) {
                if let expected { if Data(SHA384.hash(data: cached)) == expected { continue } } else if cachedManifest == manifestData { continue }
            }
            if name == "Image.dmg" { status("Downloading Apple's developer tools (about 17 MB, only once)…") }
            let data = try HTTP.get(URL(string: mirror + folder + "/" + name)!)
            if let expected, Data(SHA384.hash(data: data)) != expected {
                throw NativeError("the downloaded developer tools don't match Apple's manifest (\(name)); try again later")
            }
            try data.write(to: url, options: .atomic)
        }
        if cachedManifest != manifestData { try manifestData.write(to: manifestURL, options: .atomic) }   // last: marks the set complete
        return Files(directory: directory, identity: identity)
    }

    // MARK: Helpers

    /// An integer from a manifest or the device: a number, or a string such as "0x8020".
    static func number(_ value: Any?) -> UInt64? {
        if let n = value as? NSNumber { return n.uint64Value }
        if let s = value as? String {
            return s.lowercased().hasPrefix("0x") ? UInt64(s.dropFirst(2), radix: 16) : UInt64(s)
        }
        return nil
    }

    private static func flag(_ value: XPC?) -> Bool {
        switch value {
        case .bool(let b)?: return b
        case .uint64(let v)?: return v != 0
        case .int64(let v)?: return v != 0
        default: return false
        }
    }

    private static func bigEndian(_ v: UInt64) -> Data { withUnsafeBytes(of: v.bigEndian) { Data($0) } }
}

/// cryptexd's remote service: `{routine, argv}` requests answered with `{error: 0, argv}` or `{cferr}`.
final class Cryptexd {
    static let serviceName = "com.apple.security.cryptexd.remote"
    static let ddiIdentifier = "com.apple.MobileAsset.DDI"

    private let device: NativeDevice
    init(_ device: NativeDevice) { self.device = device }

    var isDisconnected: Bool { device.tunnel.isClosed }

    /// One request on its own connection; returns the reply's `argv`.
    func invoke(_ routine: String, _ argv: [(String, XPC)] = []) throws -> XPC? {
        let connection = try device.open(Self.serviceName)
        defer { connection.close() }
        return try Self.unwrap(routine, try connection.request(.dict([("routine", .string(routine)), ("argv", .dict(argv))]), timeout: 30))
    }

    static func unwrap(_ routine: String, _ reply: XPC) throws -> XPC? {
        if let cferr = reply["cferr"] {
            let text = cferr["cferr_userinfo"]?["NSLocalizedDescription"]?.string ?? cferr.description
            throw NativeError("cryptexd \(routine): \(text)")
        }
        switch reply["error"] {
        case .uint64(let v)? where v != 0: throw NativeError("cryptexd \(routine): error \(v)")
        case .int64(let v)? where v != 0: throw NativeError("cryptexd \(routine): error \(v)")
        default: return reply["argv"]
        }
    }

    /// The installed developer-image cryptex's version, or nil.
    func installedDDI() throws -> String? {
        guard case .array(let list)? = try invoke("copy-installed")?["remote-cryptex-array"] else { return nil }
        let ddi = list.first { $0["remote-cryptex-identifier"]?.string == Self.ddiIdentifier }
        return ddi.map { $0["remote-cryptex-version"]?.string ?? "?" }
    }

    func uninstall(_ identifier: String) throws {
        _ = try invoke("uninstall", [("remote-cryptex-identifier", .string(identifier))])
    }

    /// The chip's identity (img4_chip_chip, img4_chip_ecid, img4_chip_cpro, …): goes only to Apple's signing server.
    func personalizationIdentifiers() throws -> XPC {
        guard let argv = try invoke("read-personalization-id") else { throw NativeError("cryptexd: no identifiers") }
        return argv
    }

    /// The current nonce of a nonce domain, by handle (a build identity's `Cryptex1,NonceDomain`).
    func nonce(handle: UInt64) throws -> Data {
        guard case .data(let blob)? = try invoke("get-nonce", [("nonce-domain-handle", .uint64(handle))])?["nonce"], blob.count >= 6 else {
            throw NativeError("cryptexd: no nonce")
        }
        // A 2-byte lead, the nonce, then its length as a little-endian u32.
        let b = [UInt8](blob)
        let length = Int(b[b.count - 4]) | Int(b[b.count - 3]) << 8 | Int(b[b.count - 2]) << 16 | Int(b[b.count - 1]) << 24
        guard length > 0, 2 + length <= b.count - 4 else { throw NativeError("cryptexd: odd nonce") }
        return Data(b[2 ..< 2 + length])
    }

    /// The request announces the five files; their bytes follow on streams of their own, then cryptexd replies.
    func install(image: Data, trustCache: Data, ticket: Data, info: Data, volumeHash: Data, properties: XPC) throws {
        let files: [(String, Data)] = [("image", image), ("trustcache", trustCache), ("im4m", ticket), ("info", info), ("volumehash", volumeHash)]
        var argv: [(String, XPC)] = [
            ("auth", .uint64(0)),
            ("client-version", .uint64(3)),
            ("cryptex1-properties", properties),
            ("image-type-index", .int64(10)),      // Cryptex1,GenericDmg
            ("nonce-persistence", .uint64(1)),
            ("persistence", .uint64(2)),           // kept until a software update, as Xcode does
        ]
        for (i, (key, bytes)) in files.enumerated() { argv.append((key, .fileTransfer(id: UInt64(i + 1), size: UInt64(bytes.count)))) }
        let connection = try device.open(Self.serviceName)
        defer { connection.close() }
        try connection.send(.dict([("routine", .string("install")), ("argv", .dict(argv))]), wantingReply: true)
        for (i, (_, bytes)) in files.enumerated() { try connection.sendFile(transferID: UInt64(i + 1), bytes) }
        Log.info("developer image: sent, waiting for cryptexd to confirm")
        let reply: XPC
        do { reply = try connection.receive(timeout: 90) } catch {
            throw NativeError("the iPhone didn't confirm loading the developer tools (\(error))",
                              stalled: (error as? NativeError)?.stalled ?? false)
        }
        _ = try Self.unwrap("install", reply)
    }
}

/// mobile_image_mounter through lockdown: plist commands, plus the raw image bytes after ReceiveBytes.
final class ImageMounter {
    static let serviceName = "com.apple.mobile.mobile_image_mounter"
    /// Reads are bounded (see `Lockdown.connect`'s readTimeout): a first connect where the iPhone is busy and the
    /// mounter never answers fails after this many seconds instead of hanging the whole connection forever. 90s to
    /// match cryptexd's install timeout and to leave room for the device to write and verify the ~17 MB image.
    static let readTimeout = 90
    private let lockdown: Lockdown
    private var stream: ServiceStream

    init(_ lockdown: Lockdown) throws {
        self.lockdown = lockdown
        stream = try lockdown.connect(try lockdown.startService(Self.serviceName), readTimeout: Self.readTimeout)
    }

    func close() { stream.close() }

    func reconnect() throws {
        stream.close()
        stream = try lockdown.connect(try lockdown.startService(Self.serviceName), readTimeout: Self.readTimeout)
    }

    func request(_ message: [String: Any]) throws -> [String: Any] {
        try Lockdown.sendPlist(message, on: stream)
        return try receive()
    }

    func receive() throws -> [String: Any] { try Lockdown.receivePlist(from: stream) }
    func send(_ bytes: Data) throws { try stream.write(bytes) }

    func isMounted(_ type: String) throws -> Bool {
        let lookup = try request(["Command": "LookupImage", "ImageType": type])
        if !lookup.isEmpty, lookup["ImagePresent"] as? Bool ?? true {
            if let list = lookup["ImageSignature"] as? [Any] { if !list.isEmpty { return true } } else if lookup["ImageSignature"] != nil { return true }
        }
        // LookupImage can come back empty for a mounted image (seen on iOS 27); CopyDevices lists it.
        let devices = try request(["Command": "CopyDevices"])
        return (devices["EntryList"] as? [[String: Any]] ?? []).contains { $0["DiskImageType"] as? String == type }
    }

    /// Where images of this type are mounted (a personalized developer image normally sits at /System/Developer).
    func mountPaths(_ type: String) throws -> [String] {
        let devices = try request(["Command": "CopyDevices"])
        return (devices["EntryList"] as? [[String: Any]] ?? [])
            .filter { $0["DiskImageType"] as? String == type }
            .compactMap { $0["MountPath"] as? String }
    }

    /// Unmounts an image, as pymobiledevice3 does: the iPhone answers with an Error key when it refuses.
    func unmount(_ type: String, at path: String) throws {
        let reply = try request(["Command": "UnmountImage", "ImageType": type, "MountPath": path, "ImageSignature": Data()])
        if let error = reply["Error"] {
            throw NativeError("UnmountImage: \(reply["DetailedError"] as? String ?? "\(error)")")
        }
    }
}

/// Apple's signing server (TSS). The request is a plist; the answer is form-encoded with the plist at the end.
enum TSS {
    static let url = URL(string: "https://gs.apple.com/TSS/controller?action=2")!

    static func sign(_ tags: [String: Any]) throws -> [String: Any] {
        var body: [String: Any] = ["@HostPlatformInfo": "mac", "@VersionInfo": "libauthinstall-1104.0.9", "@UUID": UUID().uuidString]
        body.merge(tags) { $1 }
        var request = URLRequest(url: url, timeoutInterval: 60)
        request.httpMethod = "POST"
        request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.setValue("InetURL/1.0", forHTTPHeaderField: "User-Agent")
        request.httpBody = try PropertyListSerialization.data(fromPropertyList: body, format: .xml, options: 0)
        let answer: Data
        do { answer = try HTTP.send(request) } catch {
            throw NativeError("couldn't reach Apple's signing server: \(error.localizedDescription)")
        }
        let text = String(decoding: answer.prefix(4096), as: UTF8.self)
        let message = text.components(separatedBy: "MESSAGE=").dropFirst().first?.components(separatedBy: "&").first ?? "no answer"
        guard message == "SUCCESS" else { throw NativeError("Apple's signing server refused: \(message)") }
        guard let start = answer.range(of: Data("REQUEST_STRING=".utf8)),
              let plist = try PropertyListSerialization.propertyList(from: answer.subdata(in: start.upperBound ..< answer.endIndex), format: nil) as? [String: Any]
        else { throw NativeError("Apple's signing server sent an unreadable answer") }
        return plist
    }
}

enum HTTP {
    static func get(_ url: URL) throws -> Data { try send(URLRequest(url: url, timeoutInterval: 120)) }

    /// Blocking; never call it on the main thread.
    static func send(_ request: URLRequest) throws -> Data {
        let done = DispatchSemaphore(value: 0)
        var result: Result<Data, Error> = .failure(NativeError("no answer"))
        let task = URLSession.shared.dataTask(with: request) { data, response, error in
            if let error {
                result = .failure(error)
            } else if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                result = .failure(NativeError("\(request.url?.host ?? "server") answered \(http.statusCode)"))
            } else {
                result = .success(data ?? Data())
            }
            done.signal()
        }
        task.resume()
        // The request's own limit starts again with every byte, so a trickle would go on for days.
        if done.wait(timeout: .now() + 900) == .timedOut {
            task.cancel()
            done.wait()
            throw NativeError("\(request.url?.host ?? "the server") is too slow")
        }
        return try result.get()
    }
}
