import AppKit
import SwiftUI

/// Copies files either way and shares one Mac folder with the remote computer.
final class Transfers: ObservableObject {
    struct Entry: Decodable, Identifiable { var name: String, dir: Bool, size: Int; var id: String { name } }
    struct Listing: Decodable { var path: String, entries: [Entry] }

    let ssh: SSH
    @Published var running = 0
    @Published var status: String?
    @Published var listing = Listing(path: "", entries: [])
    @Published var error: String?
    @Published var shared: URL?
    private var share: [Process] = []

    init(_ ssh: SSH) { self.ssh = ssh }

    @MainActor func go(_ path: String) async {
        do { listing = try JSONDecoder().decode(Listing.self, from: await ssh.list(path)); error = nil }
        catch { self.error = error.localizedDescription }
    }

    /// `to` nil: the remote Downloads folder.
    func upload(_ files: [URL], to: String?) {
        let what = files.count == 1 ? files[0].lastPathComponent : "\(files.count) items"
        copy("Sending \(what)…", "Sent \(what) to \(to.map { ($0 as NSString).lastPathComponent } ?? "Downloads")") { [ssh] in
            var dir = to
            if dir == nil {
                dir = await ssh.downloads()
                guard dir != nil else { return nil }
            }
            return ssh.scp(files.map(\.path.precomposedStringWithCanonicalMapping), to: ssh.remotePath(dir! + "/", fetch: false))
        } then: { [weak self] in if let self, let to { Task { await self.go(to) } } }
    }

    func download(_ path: String, to: URL) {
        let name = (path as NSString).lastPathComponent
        var target = to.appendingPathComponent(name), n = 2 // never overwrite something on this Mac
        while FileManager.default.fileExists(atPath: target.path) {
            let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
            target = to.appendingPathComponent("\(base) \(n)" + (ext.isEmpty ? "" : ".\(ext)")); n += 1
        }
        copy("Getting \(name)…", "\(name) is in \(to.lastPathComponent)") { [ssh] in ssh.scp([ssh.remotePath(path, fetch: true)], to: target.path) } then: {}
    }

    private func copy(_ during: String, _ after: String, _ make: @escaping () async -> Process?, then: @escaping () -> Void) {
        Task { @MainActor in
            running += 1; status = during
            var ok = false, why = ""
            if let p = await make() {
                let log = FileManager.default.temporaryDirectory.appendingPathComponent("desklink-" + UUID().uuidString)
                FileManager.default.createFile(atPath: log.path, contents: nil)
                p.standardOutput = FileHandle.nullDevice; p.standardInput = FileHandle.nullDevice; p.standardError = try? FileHandle(forWritingTo: log)
                if (try? await SSH.finish(p)) != nil { ok = p.terminationStatus == 0 }
                why = ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").last.map(String.init) ?? ""
                try? FileManager.default.removeItem(at: log)
            }
            running -= 1
            let text = ok ? after : "Copying failed. \(why)"
            status = text
            if ok { then() }
            try? await Task.sleep(for: .seconds(ok ? 3 : 8))
            if status == text { status = nil }
        }
    }

    /// Mounts a Mac folder at ~/DeskLink/<name> there. The remote side speaks SFTP back over our own ssh channel
    /// to Apple's sftp-server, which is confined to that one folder, so the Mac opens no port.
    func startSharing(_ u: URL) {
        stopSharing()
        let path = u.resolvingSymlinksInPath().path, mount = "~/DeskLink/" + shellQuote(u.lastPathComponent)
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        server.arguments = ["-p", Self.confine(path), "/usr/libexec/sftp-server"]
        let mounter = ssh.process("fusermount3 -uz \(mount) 2>/dev/null; mkdir -p \(mount) && exec sshfs \(shellQuote(":" + path)) \(mount) -o passive -f")
        let down = Pipe(), up = Pipe()
        server.standardInput = down; server.standardOutput = up; server.standardError = FileHandle.nullDevice
        mounter.standardInput = up; mounter.standardOutput = down; mounter.standardError = FileHandle.nullDevice
        mounter.terminationHandler = { [weak self] _ in DispatchQueue.main.async { if self?.share.contains(mounter) == true { self?.stopSharing() } } }
        do { try server.run(); try mounter.run() } catch { status = error.localizedDescription; return }
        share = [server, mounter]; shared = u
    }
    /// Sandbox rules that open one folder. file-read-data is named because its deny outranks an allow of file-read*.
    static func confine(_ path: String) -> String {
        let p = path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return "(version 1)(allow default)(deny network*)(deny file-write*)(deny file-read-data (subpath \"/Users\") (subpath \"/Volumes\") (subpath \"/private/var\") (subpath \"/Library\"))"
            + "(allow file-read-data file-read* file-write* (subpath \"\(p)\"))(allow file-write* (literal \"/dev/null\"))"
    }
    func stopSharing() {
        guard let u = shared else { return }
        let p = share; share = []; shared = nil
        Task { [ssh] in
            _ = await ssh.run("fusermount3 -uz ~/DeskLink/\(shellQuote(u.lastPathComponent)); rmdir ~/DeskLink/\(shellQuote(u.lastPathComponent))")
            p.forEach { if $0.isRunning { $0.terminate() } }
        }
    }
}

enum FilesWindow {
    private static var open: [UUID: NSWindow] = [:]
    static func show(_ ssh: SSH, _ t: Transfers) {
        if let w = open[ssh.c.id], w.isVisible { w.makeKeyAndOrderFront(nil); return }
        let w = glassWindow(title: "Files on \(ssh.c.name)", size: NSSize(width: 640, height: 560), content: FilesView(t: t))
        open[ssh.c.id] = w
        w.makeKeyAndOrderFront(nil)
    }
}

private struct FilesView: View {
    @ObservedObject var t: Transfers
    @Local private var picked: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Button { Task { await t.go((t.listing.path as NSString).deletingLastPathComponent) } } label: { Image(systemName: "chevron.up") }
                    .glassButton().disabled(t.listing.path == "/").help("Up one folder").accessibilityLabel("Up one folder")
                VStack(alignment: .leading, spacing: 1) {
                    Text("Files on \(t.ssh.c.name)").font(.headline)
                    Text(t.listing.path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                }
                Spacer()
                Button("Send Files…", action: send).glassButton()
                Button("Get", action: get).buttonStyle(EmberButton()).disabled(picked == nil)
            }
            List(t.listing.entries, selection: $picked) { e in
                HStack {
                    Image(systemName: e.dir ? "folder.fill" : "doc").foregroundStyle(e.dir ? Brand.ember : .secondary).frame(width: 20)
                    Text(e.name).lineLimit(1)
                    Spacer()
                    if !e.dir { Text(Int64(e.size), format: .byteCount(style: .file)).font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
                }
                .contentShape(Rectangle())
                .simultaneousGesture(TapGesture(count: 2).onEnded { if e.dir { picked = nil; Task { await t.go(full(e.name)) } } else { picked = e.name; get() } })
                .tag(e.name)
            }
            .scrollContentBackground(.hidden).glass(18)
            .overlay { if let e = t.error { Text(e).foregroundStyle(.secondary).padding() } }
            .dropDestination(for: URL.self) { u, _ in t.upload(u.filter(\.isFileURL), to: t.listing.path); return true }
            if !t.ssh.windows { HStack { // Windows has no way to mount it
                Image(systemName: "externaldrive.connected.to.line.below").foregroundStyle(Brand.ember)
                if let u = t.shared {
                    Text("\(u.lastPathComponent) is at ~/DeskLink/\(u.lastPathComponent) there").font(.callout).lineLimit(1)
                    Spacer(); Button("Stop Sharing") { t.stopSharing() }.glassButton()
                } else {
                    Text("Share a folder of this Mac with the remote desktop").font(.callout)
                    Spacer(); Button("Choose…", action: share).glassButton()
                }
            }
            .padding(12).glass(16) }
            Text(t.status ?? "Drop files on the list or on the remote desktop to send them.").font(.caption).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 22).padding(.top, 14).padding(.bottom, 16)
        .tint(Brand.ember)
        .background(alignment: .topLeading) { EmberGlow() }
        .task { if t.listing.path.isEmpty { await t.go("~") } }
    }

    private func full(_ n: String) -> String { (t.listing.path as NSString).appendingPathComponent(n) }
    private func get() {
        guard let picked else { return }
        t.download(full(picked), to: FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0])
    }
    private func send() {
        let p = NSOpenPanel(); p.canChooseDirectories = true; p.allowsMultipleSelection = true
        if p.runModal() == .OK { t.upload(p.urls, to: t.listing.path) }
    }
    private func share() {
        let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false; p.prompt = "Share"
        p.message = "The remote computer will be able to read and change what is in this folder."
        if p.runModal() == .OK, let u = p.url { t.startSharing(u) }
    }
}
