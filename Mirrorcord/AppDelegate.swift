import AppKit

@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var windowController: MirrorWindowController!
    private var onboarding: OnboardingWindowController?

    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
        _ = delegate
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Log.info("Mirrorcord \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") ?? "?") starting on macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        AirDropRadio.shared.recoverAtLaunch()
        let firstRun = OnboardingWindowController.isNeeded
        windowController = MirrorWindowController()
        NSApp.mainMenu = buildMenu()
        if firstRun {
            showWelcome()
        } else {
            windowController.showWindow(nil)
            windowController.askHowToConnect()   // every launch: cable or Wi-Fi?
        }
        NSApp.activate(ignoringOtherApps: true)
        UpdateChecker.checkInBackground()
    }

    @objc func checkForUpdates() { UpdateChecker.checkNow() }

    /// The pinned "does it work on your device?" thread.
    @objc func sendFeedback() {
        NSWorkspace.shared.open(URL(string: "https://github.com/az-13/mirrorcord/discussions/1")!)
    }

    /// The project page, where the Star button is.
    @objc func starOnGitHub() { NSWorkspace.shared.open(MirrorWindowController.repoPage) }

    /// The bug report form, which asks for the Mac, macOS, iPhone and iOS versions.
    @objc func reportProblem() {
        NSWorkspace.shared.open(URL(string: "https://github.com/az-13/mirrorcord/issues/new?template=bug_report.yml")!)
    }

    /// The welcome screen. On first launch it comes alone (it asks cable or Wi-Fi); the iPhone window appears when it
    /// closes.
    @objc func showWelcome() {
        if let onboarding { onboarding.window?.makeKeyAndOrderFront(nil); return }
        let main = windowController!
        let controller = OnboardingWindowController()
        controller.phoneStatus = { let (text, color) = main.connectionSummary; return (text.forDevice, color) }
        controller.onConnectPage = { connection in main.use(connection) }
        controller.onFinish = { [weak self] engine, connection in
            main.use(connection)
            main.showWindow(nil)
            main.setEngine(engine)
            DispatchQueue.main.async { self?.onboarding = nil }
        }
        onboarding = controller
        controller.window?.centerOnBuiltInScreen()
        controller.showWindow(nil)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        windowController?.prepareToQuit()
    }

    @objc func showLog() {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Mirrorcord.log")
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func buildMenu() -> NSMenu {
        let main = NSMenu()
        func submenu(_ title: String, _ items: [NSMenuItem]) {
            let holder = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let menu = NSMenu(title: title)
            items.forEach(menu.addItem)
            holder.submenu = menu
            main.addItem(holder)
        }
        func item(_ title: String, _ action: Selector?, _ key: String = "", _ mods: NSEvent.ModifierFlags = [.command],
                  target: AnyObject? = nil) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
            i.keyEquivalentModifierMask = mods
            i.target = target
            return i
        }
        func hidden(_ i: NSMenuItem) -> NSMenuItem {
            i.isHidden = true
            i.allowsKeyEquivalentWhenHidden = true
            return i
        }
        let up = String(Character(UnicodeScalar(NSUpArrowFunctionKey)!))
        let down = String(Character(UnicodeScalar(NSDownArrowFunctionKey)!))

        submenu("Mirrorcord", [
            item("About Mirrorcord", #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
            item("Check for Updates…", #selector(checkForUpdates), target: self),
            .separator(),
            item("Hide Mirrorcord", #selector(NSApplication.hide(_:)), "h"),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            item("Show All", #selector(NSApplication.unhideAllApplications(_:))),
            .separator(),
            item("Quit Mirrorcord", #selector(NSApplication.terminate(_:)), "q"),
        ])
        submenu("File", [
            item("Save Screenshot to Desktop", #selector(MirrorWindowController.saveScreenshot), "s"),
            .separator(),
            item("Close Window", #selector(NSWindow.performClose(_:)), "w"),
        ])
        submenu("Edit", [
            item("Paste to iPhone", #selector(MirrorView.paste(_:)), "v"),
            .separator(),
            item("Emoji & Symbols", #selector(NSApplication.orderFrontCharacterPalette(_:)), " ", [.command, .control]),
        ])
        // iPhone Mirroring's View menu and shortcuts.
        submenu("View", [
            item("Home Screen", #selector(MirrorWindowController.pressHome), "1"),
            item("App Switcher", #selector(MirrorWindowController.openAppSwitcher), "2"),
            item("Spotlight", #selector(MirrorWindowController.openSpotlight), "3"),
            item("Control Center", #selector(MirrorWindowController.openControlCenter), "4"),
            .separator(),
            item("Zoom In", #selector(MirrorWindowController.zoomIn), "+"),
            hidden(item("Zoom In", #selector(MirrorWindowController.zoomIn), "=")),
            item("Zoom Out", #selector(MirrorWindowController.zoomOut), "-"),
            item("Actual Size", #selector(MirrorWindowController.actualSize), "0"),
            // iPhone Mirroring keeps iPhone Size on the toolbar, not in this menu — but ⌘9 still works.
            hidden(item("iPhone Size", #selector(MirrorWindowController.iPhoneSize), "9")),
            .separator(),
            item("Always Show Toolbar", #selector(MirrorWindowController.toggleAlwaysShowToolbar)),
        ])
        submenu("Device", [
            // Mirrorcord's first shortcuts still work.
            hidden(item("Home", #selector(MirrorWindowController.pressHome), "h", [.command, .shift])),
            hidden(item("App Switcher", #selector(MirrorWindowController.openAppSwitcher), "h", [.command, .shift, .control])),
            item("Volume Up", #selector(MirrorWindowController.volumeUp), up),
            item("Volume Down", #selector(MirrorWindowController.volumeDown), down),
            item("Lock", #selector(MirrorWindowController.lockPhone), "l"),
            .separator(),
            item("Control iPhone", #selector(MirrorWindowController.toggleControl), "k"),
            engineMenu(),
            item("Mute iPhone Sound on Mac", #selector(MirrorWindowController.toggleSound)),
            item("Reconnect", #selector(MirrorWindowController.reconnect), "r"),
            .separator(),
            item("Connect With Cable", #selector(MirrorWindowController.connectWithCable)),
            item("Connect Over Wi-Fi", #selector(MirrorWindowController.connectOverWiFi)),
            item("Pause AirDrop Radio on Wi-Fi", #selector(MirrorWindowController.toggleAirDropPause)),
            .separator(),
            item("Show Latency…", #selector(MirrorWindowController.showLatency)),
        ])
        submenu("Window", [
            item("Keep on Top", #selector(MirrorWindowController.toggleKeepOnTop), "t", [.command, .option]),
            item("Show Real Time and Battery", #selector(MirrorWindowController.toggleRealStatusBar)),
            phoneBarMenu(),
            padClockMenu(),
            item("Show Clicks", #selector(MirrorWindowController.toggleShowClicks)),
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
        ])
        submenu("Help", [
            item("Welcome to Mirrorcord…", #selector(showWelcome), target: self),
            .separator(),
            item("Send Feedback…", #selector(sendFeedback), target: self),
            item("Report a Problem…", #selector(reportProblem), target: self),
            item("Star Mirrorcord on GitHub…", #selector(starOnGitHub), target: self),
            .separator(),
            item("Show Log File", #selector(showLog), target: self),
        ])
        return main
    }

    /// How the iPad's clock is written, for when Mirrorcord can't tell from the picture (see PadClock).
    private func padClockMenu() -> NSMenuItem {
        let holder = NSMenuItem(title: "iPad Status Bar", action: nil, keyEquivalent: "")
        let menu = NSMenu(title: "iPad Status Bar")
        for (title, clock) in [("Match the iPad", PadClock.automatic), ("24-Hour Time", .twentyFour), ("12-Hour Time", .twelve),
                               ("12-Hour Time With AM/PM", .twelveWithMarker)] {
            let item = NSMenuItem(title: title, action: #selector(MirrorWindowController.choosePadClock(_:)), keyEquivalent: "")
            item.representedObject = clock.rawValue
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Show Date", action: #selector(MirrorWindowController.togglePadDate), keyEquivalent: ""))
        holder.submenu = menu
        return holder
    }

    /// The same for an iPhone, whose settings don't show in the picture (see PhoneClock).
    private func phoneBarMenu() -> NSMenuItem {
        let holder = NSMenuItem(title: "iPhone Status Bar", action: nil, keyEquivalent: "")
        let menu = NSMenu(title: "iPhone Status Bar")
        for (title, clock) in [("Match the iPhone", PadClock.automatic), ("24-Hour Time", .twentyFour), ("12-Hour Time", .twelve)] {
            let item = NSMenuItem(title: title, action: #selector(MirrorWindowController.choosePhoneClock(_:)), keyEquivalent: "")
            item.representedObject = clock.rawValue
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Show Battery Percentage", action: #selector(MirrorWindowController.togglePhonePercentage), keyEquivalent: ""))
        holder.submenu = menu
        return holder
    }

    private func engineMenu() -> NSMenuItem {
        let holder = NSMenuItem(title: "Control Engine", action: nil, keyEquivalent: "")
        let menu = NSMenu(title: "Control Engine")
        for (title, action) in [("Native (built in, faster)", #selector(MirrorWindowController.useNativeEngine)),
                                ("Python (pymobiledevice3)", #selector(MirrorWindowController.usePythonEngine))] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = windowController
            menu.addItem(item)
        }
        holder.submenu = menu
        return holder
    }
}

extension MirrorWindowController: NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool { validate(menuItem) }
}
