import AppKit

/// Looks for a newer Mirrorcord on GitHub and offers to open its download page.
///
/// At launch it checks at most once a day and stays quiet unless there is a newer version; Mirrorcord > Check for
/// Updates… always answers. It only reads the public "latest release" record from api.github.com: nothing about the
/// Mac or the iPhone is sent. Turn the daily check off with
/// `defaults write io.github.az-13.Mirrorcord checkForUpdates -bool NO`.
@MainActor
enum UpdateChecker {
    static let latestReleaseAPI = URL(string: "https://api.github.com/repos/az-13/mirrorcord/releases/latest")!
    static let latestReleasePage = URL(string: "https://github.com/az-13/mirrorcord/releases/latest")!

    private static let enabledKey = "checkForUpdates"
    private static let lastCheckKey = "lastUpdateCheck"
    private static let skippedKey = "skippedUpdateVersion"

    struct Release {
        let version: String
        let page: URL
    }

    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    /// At launch: once a day at most, a few seconds after the window is up.
    static func checkInBackground() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: enabledKey) != nil, !defaults.bool(forKey: enabledKey) { return }
        if let last = defaults.object(forKey: lastCheckKey) as? Date, Date().timeIntervalSince(last) < 24 * 3600 { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
            fetchLatest { result in
                guard case .success(let release) = result else { return }
                defaults.set(Date(), forKey: lastCheckKey)
                guard isNewer(release.version, than: currentVersion),
                      defaults.string(forKey: skippedKey) != release.version else { return }
                offer(release, askedForIt: false)
            }
        }
    }

    /// Mirrorcord > Check for Updates….
    static func checkNow() {
        fetchLatest { result in
            switch result {
            case .success(let release):
                UserDefaults.standard.set(Date(), forKey: lastCheckKey)
                if isNewer(release.version, than: currentVersion) {
                    offer(release, askedForIt: true)
                } else {
                    tell("You're up to date", "Mirrorcord \(currentVersion) is the newest version.")
                }
            case .failure(let error):
                tell("Couldn't check for updates", error.localizedDescription)
            }
        }
    }

    /// True when version `a` is later than `b`, comparing numbers part by part ("1.10" is later than "1.9").
    nonisolated static func isNewer(_ a: String, than b: String) -> Bool {
        func parts(_ v: String) -> [Int] {
            let trimmed = v.hasPrefix("v") ? String(v.dropFirst()) : v
            return trimmed.split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? 0 }
        }
        let x = parts(a), y = parts(b)
        for i in 0..<max(x.count, y.count) {
            let p = i < x.count ? x[i] : 0, q = i < y.count ? y[i] : 0
            if p != q { return p > q }
        }
        return false
    }

    /// Reads the latest release's tag and page from GitHub. `done` runs on the main thread.
    static func fetchLatest(_ done: @escaping @MainActor (Result<Release, Error>) -> Void) {
        var request = URLRequest(url: latestReleaseAPI, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Mirrorcord/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: request) { data, response, error in
            let result: Result<Release, Error>
            if let error {
                result = .failure(error)
            } else if let data, (response as? HTTPURLResponse)?.statusCode == 200,
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let tag = json["tag_name"] as? String {
                let page = (json["html_url"] as? String).flatMap(URL.init(string:)) ?? latestReleasePage
                let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
                result = .success(Release(version: version, page: page))
            } else {
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                result = .failure(NSError(domain: "Mirrorcord", code: status, userInfo: [
                    NSLocalizedDescriptionKey: "GitHub didn't answer as expected (status \(status)). Try again later.",
                ]))
            }
            switch result {
            case .success(let release): Log.info("Update check: newest release is \(release.version), this is \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") ?? "?")")
            case .failure(let error): Log.info("Update check failed: \(error.localizedDescription)")
            }
            Task { @MainActor in done(result) }
        }.resume()
    }

    private static func offer(_ release: Release, askedForIt: Bool) {
        let alert = NSAlert()
        alert.messageText = "Mirrorcord \(release.version) is available"
        alert.informativeText = "You have \(currentVersion). Download the new version, open it, and drag Mirrorcord into "
            + "Applications to replace this one."
        alert.addButton(withTitle: "Download")
        alert.addButton(withTitle: "Later")
        if !askedForIt { alert.addButton(withTitle: "Skip This Version") }
        present(alert) { response in
            switch response {
            case .alertFirstButtonReturn: NSWorkspace.shared.open(release.page)
            case .alertThirdButtonReturn: UserDefaults.standard.set(release.version, forKey: skippedKey)
            default: break
            }
        }
    }

    private static func tell(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        present(alert) { _ in }
    }

    /// As a sheet on the front window, so the mirrored picture keeps running behind it.
    private static func present(_ alert: NSAlert, _ done: @escaping (NSApplication.ModalResponse) -> Void) {
        NSApp.activate(ignoringOtherApps: true)
        if let window = NSApp.keyWindow ?? NSApp.mainWindow, window.isVisible, window.attachedSheet == nil {
            alert.beginSheetModal(for: window, completionHandler: done)
        } else {
            done(alert.runModal())
        }
    }
}
