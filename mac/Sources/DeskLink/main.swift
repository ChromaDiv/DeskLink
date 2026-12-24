import AppKit
import AVFoundation

signal(SIGPIPE, SIG_IGN)
if CommandLine.arguments.contains("--selftest") { selfTest(); exit(0) }
if ProcessInfo.processInfo.environment["DESKLINK_ASKPASS"] != nil { Askpass.main() }

final class App: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ n: Notification) {
        NSApp.mainMenu = menu()
        HomeWindow.show()
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationShouldHandleReopen(_ a: NSApplication, hasVisibleWindows v: Bool) -> Bool { if !v { HomeWindow.show() }; return true }
    func applicationShouldTerminateAfterLastWindowClosed(_ a: NSApplication) -> Bool { false }
    func applicationWillTerminate(_ n: Notification) {
        for w in SessionWindow.open { w.s.close(); w.files.stopSharing() }
        for c in Store.shared.connections { SSH(c).disconnect() }
    }
    @objc func home(_ s: Any?) { HomeWindow.show() }
    @objc func site(_ s: Any?) { NSWorkspace.shared.open(URL(string: "https://mymaclab.com")!) }

    private func menu() -> NSMenu {
        let bar = NSMenu()
        func sub(_ title: String, _ items: [NSMenuItem]) { let m = NSMenu(title: title); items.forEach(m.addItem); let i = NSMenuItem(); i.submenu = m; bar.addItem(i) }
        func item(_ t: String, _ a: Selector?, _ k: String = "", _ m: NSEvent.ModifierFlags = .command, _ target: AnyObject? = nil) -> NSMenuItem {
            let i = NSMenuItem(title: t, action: a, keyEquivalent: k); i.keyEquivalentModifierMask = m; i.target = target; return i
        }
        let own: NSEvent.ModifierFlags = [.control, .option]
        sub("DeskLink", [item("About DeskLink", #selector(NSApplication.orderFrontStandardAboutPanel(_:))), item("MyMacLab Website", #selector(site), "", .command, self), .separator(),
                         item("Hide DeskLink", #selector(NSApplication.hide(_:)), "h"), .separator(), item("Quit DeskLink", #selector(NSApplication.terminate(_:)), "q")])
        sub("Edit", [item("Cut", #selector(NSText.cut(_:)), "x"), item("Copy", #selector(NSText.copy(_:)), "c"), item("Paste", #selector(NSText.paste(_:)), "v"),
                     item("Select All", #selector(NSText.selectAll(_:)), "a")])
        sub("Desktop", [item("Take Screenshot", #selector(SessionWindow.screenshot(_:)), "s", own), item("Start Recording", #selector(SessionWindow.record(_:)), "r", own),
                        item("Files", #selector(SessionWindow.showFiles(_:)), "o", own), item("Show Speed and Delay", #selector(SessionWindow.toggleStats(_:)), "i", own), .separator(),
                        item("Send Ctrl-Alt-Del", #selector(SessionWindow.sendCtrlAltDel(_:)), "\u{8}", own), item("Type the Clipboard as Keys", #selector(SessionWindow.typeClipboard(_:)), "v", own), .separator(),
                        item("Disconnect", #selector(SessionWindow.disconnect(_:)), "d", own)])
        sub("Window", [item("Computers", #selector(home), "0", own, self), item("Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", own),
                       item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m", own), item("Close", #selector(NSWindow.performClose(_:)), "w")])
        NSApp.windowsMenu = bar.items.last?.submenu
        return bar
    }
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
