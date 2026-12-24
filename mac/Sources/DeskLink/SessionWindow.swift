import AppKit
import Combine
import SwiftUI

/// The window around one remote desktop. Its controls sit in the title bar, so they never cover the picture;
/// in full screen they slide down with the menu bar.
final class SessionWindow: NSWindowController, NSWindowDelegate, NSMenuItemValidation {
    static var open: [SessionWindow] = []
    let s: Session
    let view: RemoteView
    let files: Transfers
    private var watching: Set<AnyCancellable> = []

    static func show(_ c: Connection, display: String, ssh: SSH) {
        if let w = open.first(where: { $0.s.ssh.c.id == c.id && $0.s.display == display }) { w.window?.makeKeyAndOrderFront(nil); return }
        let w = SessionWindow(c, display, ssh)
        open.append(w)
        w.window?.makeKeyAndOrderFront(nil)
        w.s.start()
    }

    init(_ c: Connection, _ display: String, _ ssh: SSH) {
        s = Session(c, display: display, ssh: ssh)
        view = RemoteView(s)
        files = Transfers(ssh)
        let room = NSScreen.main?.visibleFrame.size ?? NSSize(width: 1440, height: 900)
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: min(1280, room.width - 40), height: min(800, room.height - 60)),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init(window: w)
        w.title = c.name
        w.subtitle = display.hasPrefix(":") ? "\(display) on \(c.host)" : "Main screen of \(c.host)"
        w.appearance = NSAppearance(named: .darkAqua)
        w.backgroundColor = NSColor(red: 0.07, green: 0.075, blue: 0.085, alpha: 1)
        w.titlebarAppearsTransparent = true
        w.collectionBehavior = [.fullScreenPrimary]
        w.minSize = NSSize(width: 640, height: 400)
        w.isReleasedWhenClosed = false
        w.tabbingMode = .preferred // several desktops can share a window as tabs
        w.tabbingIdentifier = "desklink"
        w.delegate = self

        let box = NSView(frame: w.contentLayoutRect)
        let over = PassThroughHost(rootView: Overlay(s: s, files: files, close: { [weak self] in self?.close() }))
        over.sizingOptions = []
        for v in [view, over] as [NSView] { v.frame = box.bounds; v.autoresizingMask = [.width, .height]; box.addSubview(v) }
        w.contentView = box
        w.initialFirstResponder = view

        let bar = NSTitlebarAccessoryViewController()
        let host = NSHostingView(rootView: Controls(s: s, files: files, window: self))
        host.frame.size = host.fittingSize
        bar.view = host
        bar.layoutAttribute = .right
        w.addTitlebarAccessoryViewController(bar)
        w.center()

        view.onDrop = { [weak self] in self?.files.upload($0, to: nil) }
        s.onLive = { [weak self] in self?.live() }
        s.$hello.compactMap { $0 }.sink { [weak self] _ in DispatchQueue.main.async { self?.view.matchSize() } }.store(in: &watching)
    }
    required init?(coder: NSCoder) { fatalError() }

    private var sized = false
    private func live() {
        window?.makeFirstResponder(view)
        if window?.isKeyWindow == true { s.syncClipboard() }
        if !sized, s.prefs.mode != .match || s.hello?.anySize == false { fitWindow() }
        sized = true
        view.place(); view.matchSize()
    }

    /// Makes the window the size of the remote screen (or as large as fits, in proportion).
    @objc func fitWindow() {
        guard let w = window, !w.styleMask.contains(.fullScreen), let room = w.screen?.visibleFrame else { return }
        let chrome = w.frame.height - (w.contentView?.frame.height ?? w.frame.height)
        let k = min(1, room.width / s.size.width, (room.height - chrome) / s.size.height)
        let size = NSSize(width: (s.size.width * k).rounded(), height: (s.size.height * k).rounded() + chrome)
        w.setFrame(NSRect(x: room.midX - size.width / 2, y: room.midY - size.height / 2, width: size.width, height: size.height), display: true, animate: true)
    }

    func windowDidBecomeKey(_ n: Notification) { s.syncClipboard() }
    func windowDidResignKey(_ n: Notification) { s.send(packet("x")) } // let go of every key and button
    func windowWillClose(_ n: Notification) {
        view.tearDown(); s.close(); files.stopSharing()
        Self.open.removeAll { $0 === self }
        if Self.open.isEmpty { HomeWindow.show() }
    }

    // Menu commands
    @objc func screenshot(_ x: Any?) { s.screenshot() }
    @objc func record(_ x: Any?) { s.toggleRecording() }
    @objc func toggleStats(_ x: Any?) { s.prefs.stats.toggle() }
    @objc func typeClipboard(_ x: Any?) { s.typeClipboard() }
    @objc func sendCtrlAltDel(_ x: Any?) { s.press([37, 64, 119]) }
    @objc func showFiles(_ x: Any?) { FilesWindow.show(s.ssh, files) }
    @objc func disconnect(_ x: Any?) { close() }
    func validateMenuItem(_ i: NSMenuItem) -> Bool {
        if i.action == #selector(record) { i.title = s.recorder == nil ? "Start Recording" : "Stop Recording" }
        return s.state == .live || i.action == #selector(disconnect)
    }
}

/// Lets clicks through to the remote screen except where it shows something.
final class PassThroughHost<V: View>: NSHostingView<V> {
    override func hitTest(_ p: NSPoint) -> NSView? { let v = super.hitTest(p); return v === self ? nil : v }
}

// MARK: - Over the picture

private struct Overlay: View {
    @ObservedObject var s: Session
    @ObservedObject var files: Transfers
    let close: () -> Void

    var body: some View {
        ZStack {
            switch s.state {
            case .live: EmptyView()
            case .connecting: Waiting(title: "Opening the desktop…", detail: s.ssh.c.name)
            case .reconnecting: Waiting(title: "Reconnecting…", detail: "Your programs keep running on \(s.ssh.c.name).")
            case .ended(let why):
                VStack(spacing: 14) {
                    Image(systemName: "display.trianglebadge.exclamationmark").font(.system(size: 34)).foregroundStyle(Brand.ember)
                    Text(why).font(.headline).multilineTextAlignment(.center).textSelection(.enabled)
                    HStack {
                        Button("Close", action: close).glassButton()
                        Button("Try Again") { s.state = .connecting; s.start() }.buttonStyle(EmberButton())
                    }
                }
                .padding(28).frame(maxWidth: 420).glass(24)
            }
            VStack(spacing: 8) {
                if s.prefs.stats && s.state == .live {
                    Text(verbatim: String(format: "%d × %d   %d updates/s   %.1f Mbit/s   %d ms", Int(s.size.width), Int(s.size.height), s.stats.fps, s.stats.mbps, Int(s.stats.ping)))
                        .font(.caption.monospacedDigit().weight(.medium)).padding(.horizontal, 12).padding(.vertical, 6).glass(14)
                        .allowsHitTesting(false)
                }
                Spacer()
                if let t = s.toast ?? files.status {
                    HStack(spacing: 10) {
                        if s.toast == nil && files.running > 0 { ProgressView().controlSize(.small) }
                        Text(t).font(.callout.weight(.medium))
                    }
                    .padding(.horizontal, 16).padding(.vertical, 10).glass(18).allowsHitTesting(false)
                }
            }
            .padding(14)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct Waiting: View {
    let title: String, detail: String
    var body: some View {
        VStack(spacing: 16) {
            TimelineView(.animation) { t in
                let p = (sin(t.date.timeIntervalSinceReferenceDate * 2.2) + 1) / 2
                ZStack {
                    Circle().fill(Brand.ember).frame(width: 96, height: 96).scaleEffect(0.9 + 0.22 * p).opacity(0.24 - 0.18 * p)
                    Circle().fill(Brand.graphite).frame(width: 60, height: 60)
                    Image(systemName: "display").font(.system(size: 24, weight: .semibold)).foregroundStyle(Brand.ember)
                }
            }
            .frame(height: 110)
            Text(title).font(.title3.weight(.semibold))
            Text(detail).font(.callout).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Title bar controls

private struct Controls: View {
    @ObservedObject var s: Session
    @ObservedObject var files: Transfers
    weak var window: SessionWindow?
    @Local private var panel: String? = nil

    var body: some View {
        HStack(spacing: 2) {
            popButton("display", "Display") { DisplayPanel(s: s, window: window) }
            popButton("keyboard", "Keyboard and mouse") { InputPanel(s: s) }
            popButton(s.prefs.sound ? "speaker.wave.2" : "speaker.slash", "Sound") { SoundPanel(s: s) }
            bar("folder", "Files") { window?.showFiles(nil) }
            bar("camera", "Take a screenshot (⌃⌥S)") { s.screenshot() }
            bar(s.recorder == nil ? "record.circle" : "stop.circle.fill", s.recorder == nil ? "Record (⌃⌥R)" : "Stop recording (⌃⌥R)", on: s.recorder != nil) { s.toggleRecording() }
            bar("arrow.up.left.and.arrow.down.right", "Full screen (⌃⌥F)") { window?.window?.toggleFullScreen(nil) }
            popButton("ellipsis.circle", "More") { MorePanel(s: s, window: window) }
        }
        .padding(.trailing, 10)
        .frame(height: 28)
        .fixedSize()
    }

    private func bar(_ symbol: String, _ label: String, on: Bool = false, _ act: @escaping () -> Void) -> some View {
        Button(action: act) { BarIcon(symbol: symbol, on: on) }.buttonStyle(.plain).help(label).accessibilityLabel(label)
    }
    private func popButton<P: View>(_ symbol: String, _ label: String, @ViewBuilder _ content: @escaping () -> P) -> some View {
        bar(symbol, label, on: panel == label) { panel = panel == label ? nil : label }
            .popover(isPresented: Binding(get: { panel == label }, set: { if !$0 && panel == label { panel = nil } }), arrowEdge: .bottom) {
                content().padding(18).frame(width: 330).tint(Brand.ember)
            }
    }
}

private struct BarIcon: View {
    let symbol: String, on: Bool
    @Local private var hover = false
    var body: some View {
        Image(systemName: symbol).font(.system(size: 13.5, weight: .medium))
            .foregroundStyle(on ? Brand.ember : .white.opacity(hover ? 0.95 : 0.65))
            .frame(width: 34, height: 26)
            .background(.white.opacity(hover ? 0.12 : 0), in: Capsule())
            .contentShape(Capsule())
            .onHover { hover = $0 }
            .animation(.easeOut(duration: 0.15), value: hover)
    }
}

private struct Section<C: View>: View {
    let title: String
    @ViewBuilder var content: C
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary).accessibilityAddTraits(.isHeader)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

let presets = [(1280, 720), (1440, 900), (1680, 1050), (1920, 1080), (2560, 1080), (2560, 1440), (3440, 1440), (3840, 2160)]

private struct DisplayPanel: View {
    @ObservedObject var s: Session
    weak var window: SessionWindow?
    @Local private var custom = ""

    private var any: Bool { s.hello?.anySize == true }
    private var sizes: [(Int, Int)] { any ? presets : (s.hello?.modes ?? []).filter { $0.count == 2 }.map { ($0[0], $0[1]) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Section(title: "Picture size") {
                Picker("Picture size", selection: $s.prefs.mode) {
                    if any { Text("Match window").tag(ViewMode.match) }
                    Text("Fit").tag(any ? ViewMode.fit : s.prefs.mode == .actual ? .fit : s.prefs.mode)
                    Text("Actual").tag(ViewMode.actual)
                }
                .pickerStyle(.segmented).labelsHidden()
                Text(any && s.prefs.mode == .match ? "The remote desktop changes size with this window." : s.prefs.mode == .actual ? "One remote pixel is one point. Move to an edge to see more." : "The whole desktop, scaled to this window.")
                    .font(.caption).foregroundStyle(.secondary)
                if any && s.prefs.mode == .match { Toggle("Use every Retina pixel (smaller text)", isOn: $s.prefs.retina) }
            }
            Section(title: "Remote resolution") {
                HStack {
                    Menu(String("\(Int(s.size.width)) × \(Int(s.size.height))")) {
                        ForEach(sizes.indices, id: \.self) { i in Button(String("\(sizes[i].0) × \(sizes[i].1)")) { set(sizes[i].0, sizes[i].1) } }
                    }
                    .disabled(sizes.isEmpty)
                    Button("Fit Window to It") { window?.fitWindow() }
                }
                if any {
                    HStack {
                        TextField("Custom, like 1600x1000", text: $custom).textFieldStyle(.roundedBorder).onSubmit(setCustom)
                        Button("Set", action: setCustom).disabled(parseSize(custom) == nil)
                    }
                }
            }
            if let m = s.hello?.monitors, m.count > 1 {
                Section(title: "Monitor") {
                    Picker("Monitor", selection: Binding(get: { s.hello?.monitor ?? -1 }, set: { s.chooseMonitor($0) })) {
                        Text("All").tag(-1)
                        ForEach(m.indices, id: \.self) { Text("\($0 + 1)").tag($0) }
                    }
                    .pickerStyle(.segmented).labelsHidden()
                }
            }
            Section(title: "Quality") {
                Slider(value: Binding(get: { Double(s.prefs.quality) }, set: { s.prefs.quality = Int($0) }), in: 0...100, step: 10) { Text("Quality") }
                    minimumValueLabel: { Text("Faster").font(.caption) } maximumValueLabel: { Text("Sharper").font(.caption) }.labelsHidden()
                Toggle("Exact pixels when the picture is still", isOn: $s.prefs.lossless)
                HStack {
                    Picker("Up to", selection: $s.prefs.fps) { ForEach([15, 30, 60, 120], id: \.self) { Text("\($0) fps").tag($0) } }
                    Picker("Speed", selection: $s.prefs.maxMbps) { Text("Automatic").tag(0); ForEach([2, 5, 10, 20, 40], id: \.self) { Text("\($0) Mbit/s").tag($0) } }
                }
            }
            Toggle("Show speed and delay (⌃⌥I)", isOn: $s.prefs.stats)
        }
    }

    private func set(_ w: Int, _ h: Int) { if s.prefs.mode == .match { s.prefs.mode = .fit }; s.requestSize(w, h) }
    private func setCustom() { if let (w, h) = parseSize(custom) { set(w, h) } }
}

func parseSize(_ t: String) -> (Int, Int)? {
    let p = t.lowercased().replacingOccurrences(of: "×", with: "x").split(separator: "x").map { Int($0.trimmingCharacters(in: .whitespaces)) }
    guard p.count == 2, let w = p[0], let h = p[1], (320...5120).contains(w), (200...2880).contains(h) else { return nil }
    return (w, h)
}

private struct InputPanel: View {
    @ObservedObject var s: Session
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Section(title: "Keyboard") {
                Toggle("⌘ works as Ctrl", isOn: $s.prefs.commandIsControl)
                Toggle("Send ⌘ shortcuts to the remote desktop", isOn: $s.prefs.sendShortcuts)
                Toggle("Also ⌘Tab, ⌘Space and other Mac ones", isOn: $s.prefs.systemShortcuts)
                Text("⌃⌥ shortcuts always stay with DeskLink.").font(.caption).foregroundStyle(.secondary)
            }
            Section(title: "Send keys") {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                    key("Ctrl Alt Del", [37, 64, 119]); key(s.ssh.windows ? "Windows" : "Super", [133]); key("Alt Tab", [64, 23])
                    key("Alt F4", [64, 70]); s.ssh.windows ? key("Task Manager", [37, 50, 9]) : key("Ctrl Alt T", [37, 64, 28]); key("Print", [107])
                }
                Button("Type the Clipboard as Keys") { s.typeClipboard() }.help("For places that don't accept a paste, such as login screens")
            }
            Section(title: "Access") {
                Toggle("Share the clipboard", isOn: $s.prefs.clipboard)
                Toggle("Watch only", isOn: $s.prefs.viewOnly)
            }
        }
    }
    private func key(_ t: String, _ k: [Int]) -> some View { Button { s.press(k) } label: { Text(t).frame(maxWidth: .infinity) } }
}

private struct SoundPanel: View {
    @ObservedObject var s: Session
    var body: some View {
        Section(title: "Sound") {
            Toggle("Play the remote computer's sound here", isOn: $s.prefs.sound)
            if !s.ssh.windows {
                Toggle("Use this Mac's microphone there", isOn: Binding(get: { s.micOn }, set: { _ in s.toggleMic() }))
                Text("Programs there see it as DeskLink-Microphone.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

private struct MorePanel: View {
    @ObservedObject var s: Session
    weak var window: SessionWindow?
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Section(title: "Remote computer") {
                Button("Open a Terminal There") { openTerminal(s.ssh) }
                Button("Lock the Desktop") { s.lock() }
                Toggle("Lock it when I disconnect", isOn: $s.prefs.lockOnClose)
            }
            Section(title: "Connection") {
                Text("Encrypted by SSH. Virtual desktops keep running after you disconnect.").font(.caption).foregroundStyle(.secondary)
                Button("Disconnect") { window?.close() }.buttonStyle(EmberButton())
            }
        }
    }
}

/// Runs a command in Terminal, where ssh can ask its own questions (sudo passwords, for example).
func inTerminal(_ p: Process) {
    let u = FileManager.default.temporaryDirectory.appendingPathComponent("DeskLink-\(UUID().uuidString).command")
    let line = ([p.executableURL!.path] + (p.arguments ?? [])).map(shellQuote).joined(separator: " ")
    guard (try? "#!/bin/sh\nrm -f \"$0\"\nclear\n\(line)\n".write(to: u, atomically: true, encoding: .utf8)) != nil else { return }
    try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: u.path)
    NSWorkspace.shared.open(u)
}
func openTerminal(_ ssh: SSH, _ command: String? = nil) {
    let p = ssh.process(command ?? "")
    p.arguments = p.arguments!.map { $0 == "-T" ? "-t" : $0 }.filter { !$0.isEmpty }
    inTerminal(p)
}
