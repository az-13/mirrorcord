import AppKit

@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var windowController: MirrorWindowController!

    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
        _ = delegate
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Log.info("Pocketpane \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") ?? "?") starting on macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        NSApp.mainMenu = buildMenu()
        windowController = MirrorWindowController()
        windowController.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    @objc func showLog() {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Pocketpane.log")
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
        let up = String(Character(UnicodeScalar(NSUpArrowFunctionKey)!))
        let down = String(Character(UnicodeScalar(NSDownArrowFunctionKey)!))

        submenu("Pocketpane", [
            item("About Pocketpane", #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
            .separator(),
            item("Hide Pocketpane", #selector(NSApplication.hide(_:)), "h"),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            item("Show All", #selector(NSApplication.unhideAllApplications(_:))),
            .separator(),
            item("Quit Pocketpane", #selector(NSApplication.terminate(_:)), "q"),
        ])
        submenu("File", [
            item("Save Screenshot to Desktop", #selector(MirrorWindowController.saveScreenshot), "s"),
            .separator(),
            item("Close Window", #selector(NSWindow.performClose(_:)), "w"),
        ])
        submenu("Edit", [
            item("Paste to iPhone", #selector(MirrorView.paste(_:)), "v"),
        ])
        submenu("Device", [
            item("Home", #selector(MirrorWindowController.pressHome), "h", [.command, .shift]),
            item("App Switcher", #selector(MirrorWindowController.openAppSwitcher), "h", [.command, .shift, .control]),
            item("Volume Up", #selector(MirrorWindowController.volumeUp), up),
            item("Volume Down", #selector(MirrorWindowController.volumeDown), down),
            item("Lock", #selector(MirrorWindowController.lockPhone), "l"),
            .separator(),
            item("Control iPhone", #selector(MirrorWindowController.toggleControl), "k"),
            item("Mute iPhone Sound on Mac", #selector(MirrorWindowController.toggleSound)),
            item("Reconnect", #selector(MirrorWindowController.reconnect), "r"),
            .separator(),
            item("Show Latency…", #selector(MirrorWindowController.showLatency)),
        ])
        submenu("Window", [
            item("Keep on Top", #selector(MirrorWindowController.toggleKeepOnTop), "t", [.command, .option]),
            item("Show Clicks", #selector(MirrorWindowController.toggleShowClicks)),
            item("Actual Size", #selector(MirrorWindowController.actualSize), "0"),
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
        ])
        submenu("Help", [
            item("Show Log File", #selector(showLog), target: self),
        ])
        return main
    }
}

extension MirrorWindowController: NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool { validate(menuItem) }
}
