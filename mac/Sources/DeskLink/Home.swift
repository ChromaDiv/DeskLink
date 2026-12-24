import AppKit
import Combine
import Network
import SwiftUI

enum HomeWindow {
    private static var window: NSWindow?
    static func show() {
        if window == nil { window = glassWindow(title: "DeskLink", size: NSSize(width: 820, height: 600), content: HomeView()) }
        window?.makeKeyAndOrderFront(nil)
    }
    static func hide() { window?.orderOut(nil) }
}

/// What a computer says about itself (`desklink info`).
struct HostInfo: Decodable {
    struct Desktop: Decodable, Identifiable { var display, kind, name: String; var started, width, height: Int; var locked: Bool?; var note: String?; var id: String { display } }
    var version: Int, host, os, mac: String, desktops: [String], wayland: Bool, sessions: [Desktop]
}

/// Opening a computer: connect, then choose a desktop, or set the computer up first.
final class Opening: ObservableObject {
    enum Step { case connecting, setup, settingUp, inTerminal, choose(HostInfo), failed(String) }
    static let shared = Opening()
    static let hostVersion = 2
    @Published var step = Step.connecting
    @Published private(set) var ssh: SSH?
    private var task: Task<Void, Never>?
    private var updated = false

    func open(_ c: Connection, choose: Bool = false) {
        task?.cancel()
        let s = SSH(c); ssh = s; step = .connecting; updated = false
        task = Task { @MainActor in await self.look(s, choose: choose) }
    }
    func refresh() { if let ssh { task = Task { @MainActor in await self.look(ssh, choose: true) } } }
    func cancel() { task?.cancel(); task = nil; ssh = nil }

    @MainActor private func look(_ s: SSH, choose: Bool) async {
        do {
            try await s.connect(); await s.look()
            let i = try JSONDecoder().decode(HostInfo.self, from: await s.host("info"))
            guard ssh === s else { return }
            if i.version < Self.hostVersion { if !updated { updated = true; setUp() } else { step = .setup }; return } // brings an older host side up to date
            if var c = Store.shared.connections.first(where: { $0.id == s.c.id }) {
                if !i.mac.isEmpty { c.mac = i.mac }
                c.windows = s.windows
                c.used = Date(); Store.shared.update(c)
                if c.reopenLast, !choose, i.sessions.contains(where: { $0.display == c.lastDisplay && $0.locked != true }) { show(c.lastDisplay); return }
            }
            step = .choose(i)
        } catch is SSH.NeedsSetup { if ssh === s { step = .setup } }
        catch { if ssh === s { step = .failed(error.localizedDescription) } }
    }

    func show(_ display: String) {
        guard let ssh, var c = Store.shared.connections.first(where: { $0.id == ssh.c.id }) else { return }
        c.lastDisplay = display; Store.shared.update(c)
        SessionWindow.show(c, display: display, ssh: ssh)
        self.ssh = nil
        HomeWindow.hide()
    }

    func start(_ size: (Int, Int), _ command: String) {
        guard let ssh else { return }
        step = .connecting
        task = Task { @MainActor in
            do {
                let d = try await ssh.host("new \(size.0)x\(size.1)" + (command.isEmpty ? "" : " " + shellQuote(command)))
                let display = String(decoding: d, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if self.ssh === ssh { show(display) }
            } catch { step = .failed(error.localizedDescription) }
        }
    }
    /// The user signed in over SSH as the owner of that screen, so they may unlock it, like anyone with its password.
    func unlock(_ display: String) {
        guard let ssh else { return }
        step = .connecting
        task = Task { @MainActor in
            do { _ = try await ssh.host("unlock"); if self.ssh === ssh { show(display) } } catch { step = .failed(error.localizedDescription) }
        }
    }
    func end(_ display: String) {
        guard let ssh else { return }
        Task { @MainActor in _ = try? await ssh.host("end \(display)"); refresh() }
    }

    /// Copies the host side over and installs it. If sudo wants a password, that happens in Terminal.
    func setUp() {
        guard let ssh, let dir = Bundle.main.resourceURL?.appendingPathComponent("host").path else { return }
        step = .settingUp
        task = Task { @MainActor in
            if ssh.windows {
                let tar = await ssh.run(tool: "/usr/bin/tar", args: ["--no-xattrs", "-cf", "-", "-C", dir + "/windows", "desklink.cs", "install.ps1"])
                let sent = await ssh.run("cmd /c \"(if not exist %TEMP%\\desklink mkdir %TEMP%\\desklink) && tar -xf - -C %TEMP%\\desklink\"", input: tar.out)
                guard tar.status == 0, sent.status == 0 else { step = .failed("Couldn't copy DeskLink to \(ssh.c.name). \(sent.err)"); return }
                let r = await ssh.run("cmd /c powershell -NoProfile -ExecutionPolicy Bypass -File %TEMP%\\desklink\\install.ps1")
                if r.status == 0 { refresh() } else { step = .failed(SSH.lastLine(r.err) ?? "Setup stopped.") }
                return
            }
            let tar = await ssh.run(tool: "/usr/bin/tar", args: ["--no-xattrs", "-cf", "-", "-C", dir, "desklink", "desklink-stream.c", "wayland.c", "install.sh"])
            let sent = await ssh.run("mkdir -p \(SSH.remote) && cd \(SSH.remote) && tar xf -", input: tar.out)
            guard tar.status == 0, sent.status == 0 else { step = .failed("Couldn't copy DeskLink to \(ssh.c.name). \(sent.err)"); return }
            let r = await ssh.run("sh \(SSH.remote)/install.sh")
            if r.status == 3 { // sudo wants a password
                step = .inTerminal
                openTerminal(ssh, "sh \(SSH.remote)/install.sh; echo; echo 'You can close this window and go back to DeskLink.'")
                return
            }
            if r.status == 0 { refresh() } else { step = .failed("Setup stopped: " + (r.err.split(separator: "\n").suffix(3).joined(separator: "\n"))) }
        }
    }
}

// MARK: - Home

struct HomeView: View {
    @ObservedObject var store = Store.shared
    @ObservedObject var opening = Opening.shared
    @ObservedObject var nearby = Nearby.shared
    @Local private var editing: Connection? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 58, height: 58).shadow(color: .black.opacity(0.25), radius: 8, y: 3)
                VStack(alignment: .leading, spacing: 1) {
                    Text("DeskLink").font(.system(size: 28, weight: .bold)).tracking(-0.5)
                    Text("by ChromaDiv").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
                Spacer()
                if opening.ssh == nil { Button { editing = Connection() } label: { Label("Add Computer", systemImage: "plus") }.buttonStyle(EmberButton()).keyboardShortcut("n") }
                else { Button { opening.cancel() } label: { Label("Computers", systemImage: "chevron.left") }.glassButton().controlSize(.large).keyboardShortcut(.cancelAction) }
            }
            .padding(.top, 34).padding(.bottom, 22)
            if let ssh = opening.ssh { OpeningView(o: opening, name: ssh.c.name).id(ssh.c.id) } else { computers }
        }
        .padding(.horizontal, 28).padding(.bottom, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(alignment: .topLeading) { EmberGlow() }
        .tint(Brand.ember)
        .sheet(item: $editing) { Editor(c: $0) }
        .task { nearby.look() }
    }

    private var computers: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                if store.connections.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Your computers, on this Mac").font(.title2.weight(.semibold))
                        Text("Add a Linux or Windows computer you can reach with SSH. DeskLink sets up the rest, and nothing new is opened to the internet.")
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(22).frame(maxWidth: .infinity, alignment: .leading).glass(22)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 230), spacing: 16)], spacing: 16) {
                        ForEach(store.connections.sorted { $0.used > $1.used }) { c in Card(c: c, online: nearby.online[c.id]) { editing = c } }
                    }
                }
                let found = nearby.found.filter { f in !store.connections.contains { $0.host == f.host } }
                if !found.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Found").font(.headline).foregroundStyle(.secondary)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 230), spacing: 12)], spacing: 12) {
                            ForEach(found) { f in
                                Button { editing = Connection(name: f.name, host: f.host) } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: f.symbol).foregroundStyle(Brand.ember).frame(width: 22)
                                        VStack(alignment: .leading) { Text(f.name).fontWeight(.medium).lineLimit(1); Text(f.from).font(.caption).foregroundStyle(.secondary) }
                                        Spacer(); Image(systemName: "plus").foregroundStyle(.secondary)
                                    }
                                    .padding(12).contentShape(Rectangle())
                                }
                                .buttonStyle(.plain).glass(16, interactive: true)
                            }
                        }
                    }
                }
            }
            .padding(2)
        }
        .scrollIndicators(.never)
    }
}

private struct Card: View {
    let c: Connection, online: Bool?
    let edit: () -> Void

    var body: some View {
        Button { Opening.shared.open(c) } label: {
            VStack(alignment: .leading, spacing: 0) {
                ZStack {
                    LinearGradient(colors: [Brand.graphite, Color(white: 0.07)], startPoint: .topLeading, endPoint: .bottomTrailing)
                    if let i = NSImage(contentsOf: Store.thumb(c.id)) { Image(nsImage: i).resizable().aspectRatio(contentMode: .fill) }
                    else { Image(systemName: "display").font(.system(size: 34, weight: .medium)).foregroundStyle(Brand.ember) }
                }
                .frame(height: 138).frame(maxWidth: .infinity).clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .padding(8)
                HStack(spacing: 8) {
                    Circle().fill(online == true ? Color.green : .secondary.opacity(0.5)).frame(width: 8, height: 8)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(c.name).font(.headline).lineLimit(1)
                        Text(c.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                }
                .padding(.horizontal, 14).padding(.bottom, 13).padding(.trailing, 26)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .glass(20, interactive: true)
        .overlay(alignment: .bottomTrailing) {
            Menu { actions } label: { Image(systemName: "ellipsis").frame(width: 26, height: 26).contentShape(Rectangle()) }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().padding(12).accessibilityLabel("More for \(c.name)")
        }
        .contextMenu { actions }
        .accessibilityLabel("Open \(c.name), \(online == true ? "online" : "not reachable")")
    }

    @ViewBuilder private var actions: some View {
        Button("Choose a Desktop…") { Opening.shared.open(c, choose: true) }
        Button("Open Terminal") { openTerminal(SSH(c)) }
        if !c.mac.isEmpty { Button("Wake") { wake(c.mac) } }
        Divider()
        Button("Edit…", action: edit)
        Button("Remove…", role: .destructive) {
            let a = NSAlert(); a.messageText = "Remove \(c.name)?"
            a.informativeText = "Its settings and saved password are deleted from this Mac. Nothing changes on the computer itself."
            a.addButton(withTitle: "Remove"); a.addButton(withTitle: "Cancel")
            if a.runModal() == .alertFirstButtonReturn { Store.shared.remove(c) }
        }
    }
}

/// Wake-on-LAN: works on the same network, if the computer's BIOS allows it.
func wake(_ mac: String) {
    guard let p = magicPacket(mac) else { return }
    let fd = socket(AF_INET, SOCK_DGRAM, 0); defer { close(fd) }
    var on: Int32 = 1; setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &on, 4)
    var a = sockaddr_in(); a.sin_family = sa_family_t(AF_INET); a.sin_port = UInt16(9).bigEndian; a.sin_addr.s_addr = INADDR_BROADCAST
    _ = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, p, p.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
}
func magicPacket(_ mac: String) -> [UInt8]? {
    let b = mac.split(separator: ":").compactMap { UInt8($0, radix: 16) }
    return b.count == 6 ? [UInt8](repeating: 0xFF, count: 6) + (0..<16).flatMap { _ in b } : nil
}

private struct Editor: View {
    @Environment(\.dismiss) private var dismiss
    @Local private var c: Connection
    @Local private var port: String
    init(c: Connection) { _c = Local(wrappedValue: c); _port = Local(wrappedValue: String(c.port)) }

    private var result: Connection {
        var r = c
        r.host = c.host.trimmingCharacters(in: .whitespaces); r.user = c.user.trimmingCharacters(in: .whitespaces)
        r.name = c.name.trimmingCharacters(in: .whitespaces).isEmpty ? r.host : c.name.trimmingCharacters(in: .whitespaces)
        r.port = Int(port) ?? 0
        return r
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(Store.shared.connections.contains { $0.id == c.id } ? "Edit Computer" : "Add Computer").font(.title2.weight(.semibold))
            Form {
                TextField("Name", text: $c.name, prompt: Text("Office PC"))
                TextField("Address", text: $c.host, prompt: Text("192.168.1.20 or a name"))
                TextField("Port", text: $port)
                TextField("User", text: $c.user, prompt: Text("Same as in your SSH settings"))
                Picker("Sign in with", selection: Binding(get: { !c.keyFile.isEmpty }, set: { if $0 { chooseKey() } else { c.keyFile = "" } })) {
                    Text("Password or my SSH keys").tag(false)
                    Text(c.keyFile.isEmpty ? "A key file…" : (c.keyFile as NSString).lastPathComponent).tag(true)
                }
                Toggle("Go straight to the last desktop", isOn: $c.reopenLast)
            }
            Text("If a password is needed, DeskLink asks when it connects and can keep it in your Keychain.\n\nThe computer needs an SSH server. Windows: Settings ▸ System ▸ Optional features ▸ OpenSSH Server, then start it in Services, and sign in here as an administrator of the PC. Ubuntu: sudo apt install openssh-server.").fixedSize(horizontal: false, vertical: true).font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { Store.shared.update(result); Nearby.shared.look(); dismiss() }
                    .buttonStyle(EmberButton()).keyboardShortcut(.defaultAction).disabled(!result.valid)
            }
        }
        .padding(24).frame(width: 440).tint(Brand.ember)
    }

    private func chooseKey() {
        let p = NSOpenPanel(); p.showsHiddenFiles = true; p.directoryURL = URL(fileURLWithPath: NSHomeDirectory() + "/.ssh")
        if p.runModal() == .OK, let u = p.url { c.keyFile = u.path }
    }
}

// MARK: - After choosing a computer

private struct OpeningView: View {
    @ObservedObject var o: Opening
    let name: String
    @Local private var size = "1920x1080"
    @Local private var command = ""

    var body: some View {
        switch o.step {
        case .connecting: Waiting(title: "Connecting to \(name)…", detail: "Encrypted with SSH").frame(maxWidth: .infinity, maxHeight: .infinity)
        case .settingUp: Waiting(title: "Setting up \(name)…", detail: "Installing what DeskLink needs. This can take a few minutes.").frame(maxWidth: .infinity, maxHeight: .infinity)
        case .setup:
            message("sparkles", "Set up \(name)", o.ssh?.windows == true ? "DeskLink adds a small program to this Windows PC, and a task that runs only while you are connected. You need to sign in as an administrator. Nothing is downloaded and no port is opened." : "DeskLink adds a small program to your home folder there, and any missing Ubuntu packages (a virtual screen, and the Xfce desktop if there is none). No service is installed and no port is opened."
                    ) {
                Button("Set Up") { o.setUp() }.buttonStyle(EmberButton())
            }
        case .inTerminal:
            message("terminal", "Finish in Terminal", "\(name) needs your password to install packages. Type it in the Terminal window that just opened, then come back.") {
                Button("Continue") { o.refresh() }.buttonStyle(EmberButton())
            }
        case .failed(let why):
            message("exclamationmark.triangle", "Couldn't open \(name)", why) { Button("Try Again") { o.refresh() }.buttonStyle(EmberButton()) }
        case .choose(let i): choose(i)
        }
    }

    private func message<B: View>(_ symbol: String, _ title: String, _ text: String, @ViewBuilder _ button: () -> B) -> some View {
        VStack(spacing: 14) {
            Image(systemName: symbol).font(.system(size: 34)).foregroundStyle(Brand.ember)
            Text(title).font(.title2.weight(.semibold))
            Text(text).foregroundStyle(.secondary).multilineTextAlignment(.center).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            button()
        }
        .padding(30).frame(maxWidth: 480).glass(24).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func choose(_ i: HostInfo) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) { Text(name).font(.title2.weight(.semibold)); Text(i.os).font(.callout).foregroundStyle(.secondary) }
                    Spacer()
                    Button { o.refresh() } label: { Image(systemName: "arrow.clockwise") }.glassButton().help("Look again").accessibilityLabel("Look again")
                }
                if o.ssh?.windows != true { VStack(alignment: .leading, spacing: 12) { // Windows shows one desktop at a time
                    Label("New virtual desktop", systemImage: "plus.rectangle.on.rectangle").font(.headline)
                    if i.desktops.isEmpty {
                        Text("There is no desktop to start yet.").foregroundStyle(.secondary)
                        Button("Set Up") { o.setUp() }.buttonStyle(EmberButton())
                    } else {
                        Text("Its own screen, any size. It keeps running when you disconnect.").font(.callout).foregroundStyle(.secondary)
                        HStack {
                            Picker("Size", selection: $size) { ForEach(presets.indices, id: \.self) { Text(verbatim: "\(presets[$0].0) × \(presets[$0].1)").tag("\(presets[$0].0)x\(presets[$0].1)") } }.fixedSize()
                            TextField("Only one program (optional)", text: $command).textFieldStyle(.roundedBorder)
                            Button("Start") { o.start(parseSize(size) ?? (1920, 1080), command.trimmingCharacters(in: .whitespaces)) }.buttonStyle(EmberButton())
                        }
                    }
                }
                .padding(16).glass(20) }
                if !i.sessions.isEmpty && o.ssh?.windows != true { Text("Already running").font(.headline).foregroundStyle(.secondary).padding(.top, 8) }
                ForEach(i.sessions.filter { $0.kind == "virtual" } + i.sessions.filter { $0.kind != "virtual" }) { d in
                    HStack(spacing: 14) {
                        Button { d.locked == true ? confirmUnlock(d) : o.show(d.display) } label: {
                            HStack(spacing: 14) {
                                Image(systemName: d.kind == "physical" ? "desktopcomputer" : d.kind == "virtual" ? "rectangle.on.rectangle" : "display")
                                    .font(.system(size: 18, weight: .semibold)).foregroundStyle(Brand.ember)
                                    .frame(width: 44, height: 44).background(Brand.graphite, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(d.name).font(.headline)
                                    Text(d.note ?? (d.display.hasPrefix(":") ? "\(d.display)   " : "") + "\(d.width) × \(d.height)" + (d.locked == true ? "   locked" : "") + (d.started > 0 ? "   started \(Date(timeIntervalSince1970: Double(d.started)).formatted(.relative(presentation: .named)))" : ""))
                                        .font(.callout).foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).accessibilityLabel("Open \(d.name) \(d.display)")
                        if d.kind == "virtual" { Button("End…") { confirmEnd(d) }.glassButton() }
                    }
                    .padding(12).glass(18, interactive: true)
                }
                if i.wayland && !i.sessions.contains(where: { $0.kind == "physical" }) {
                    Label("The main screen there uses a Wayland desktop other than GNOME, which DeskLink can't show. Choose an Xorg session on its login screen, or start a virtual desktop.", systemImage: "info.circle")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(2)
        }
        .scrollIndicators(.never)
    }

    private func confirmUnlock(_ d: HostInfo.Desktop) {
        let a = NSAlert(); a.messageText = "Unlock \(name)?"
        a.informativeText = "Its screen is locked. Unlocking also shows the desktop on its own monitor, to anyone who is near it."
        a.addButton(withTitle: "Unlock and Open"); a.addButton(withTitle: "Cancel")
        if a.runModal() == .alertFirstButtonReturn { o.unlock(d.display) }
    }

    private func confirmEnd(_ d: HostInfo.Desktop) {
        let a = NSAlert(); a.messageText = "End the desktop \(d.display)?"
        a.informativeText = "Programs running on it are closed, and unsaved work in them is lost."
        a.addButton(withTitle: "End Desktop"); a.addButton(withTitle: "Cancel")
        if a.runModal() == .alertFirstButtonReturn { o.end(d.display) }
    }
}

// MARK: - Finding computers

/// Suggests computers from ~/.ssh/config, Tailscale and Bonjour, and checks which saved ones answer.
final class Nearby: ObservableObject {
    struct Found: Identifiable, Equatable { var name, host, from, symbol: String; var id: String { host } }
    static let shared = Nearby()
    @Published var found: [Found] = []
    @Published var online: [UUID: Bool] = [:]
    private var browser: NWBrowser?

    func look() {
        Task { @MainActor in
            let c = SSH(Connection())
            var all = Self.sshHosts((try? String(contentsOfFile: NSHomeDirectory() + "/.ssh/config", encoding: .utf8)) ?? "")
                .map { Found(name: $0, host: $0, from: "SSH settings", symbol: "terminal") }
            for tool in ["/usr/local/bin/tailscale", "/Applications/Tailscale.app/Contents/MacOS/Tailscale"] where FileManager.default.isExecutableFile(atPath: tool) {
                let r = await c.run(tool: tool, args: ["status", "--json"])
                all += Self.tailscale(r.out).filter { t in !all.contains { $0.host == t.host } }
                break
            }
            found = all + found.filter { f in f.symbol == "wifi" && !all.contains { $0.host == f.host } }
        }
        for c in Store.shared.connections { check(c) }
        guard browser == nil else { return }
        let b = NWBrowser(for: .bonjour(type: "_ssh._tcp", domain: nil), using: .tcp)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            let list = results.compactMap { r -> Found? in
                guard case .service(let name, _, _, _) = r.endpoint else { return nil }
                let host = name.replacingOccurrences(of: " ", with: "-") + ".local"
                return Found(name: name, host: host, from: "This network", symbol: "wifi")
            }
            DispatchQueue.main.async { self?.found = (self?.found.filter { $0.symbol != "wifi" } ?? []) + list }
        }
        b.start(queue: .main); browser = b
    }

    private func check(_ c: Connection) {
        Task { @MainActor in
            // ssh itself says which address and port an alias stands for.
            let out = String(decoding: await SSH(c).run(args: ["-G"] + (c.port == 22 ? [] : ["-p", "\(c.port)"]) + ["--", c.host]).out, as: UTF8.self)
            func value(_ k: String) -> String? { out.split(separator: "\n").first { $0.hasPrefix(k + " ") }.map { String($0.dropFirst(k.count + 1)) } }
            guard let host = value("hostname"), let port = NWEndpoint.Port(value("port") ?? "22") else { return }
            let n = NWConnection(host: .init(host), port: port, using: .tcp)
            let finish = { (ok: Bool) in self.online[c.id] = ok; n.cancel() }
            n.stateUpdateHandler = { s in
                switch s { case .ready: finish(true); case .failed: finish(false); default: break }
            }
            n.start(queue: .main)
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { if n.state != .cancelled { finish(false) } }
        }
    }

    static func sshHosts(_ config: String) -> [String] {
        config.split(separator: "\n").flatMap { l -> [String] in
            let w = l.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "=" }).map(String.init)
            guard w.first?.lowercased() == "host" else { return [] }
            return w.dropFirst().filter { !$0.contains("*") && !$0.contains("?") && !$0.contains("!") && !$0.contains("github") }
        }
    }
    static func tailscale(_ json: Data) -> [Found] {
        guard let j = try? JSONSerialization.jsonObject(with: json) as? [String: Any], let peers = j["Peer"] as? [String: [String: Any]] else { return [] }
        return peers.values.filter { ["linux", "windows"].contains($0["OS"] as? String ?? "") && $0["Online"] as? Bool == true }
            .compactMap { $0["HostName"] as? String }.sorted().map { Found(name: $0, host: $0, from: "Tailscale", symbol: "network") }
    }
}
