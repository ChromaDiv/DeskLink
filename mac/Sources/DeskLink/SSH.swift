import AppKit
import Darwin

/// Runs everything through the Mac's own ssh: your keys, ~/.ssh/config, known hosts and Tailscale names all
/// work, and nothing listens on the remote computer except the SSH server it already has.
final class SSH: @unchecked Sendable {
    let c: Connection
    static let remote = "~/.local/share/desklink"
    private(set) var windows: Bool
    /// Works whether the PC's SSH shell is cmd or PowerShell. No argument may contain spaces or quotes.
    static func onWindows(_ args: String) -> String { "cmd /c %ProgramData%\\DeskLink\\desklink.exe \(args)" }
    func command(_ args: String) -> String { windows ? Self.onWindows(args) : "exec \(Self.remote)/desklink \(args)" }
    private var control: String { Self.dir + "/c-" + c.id.uuidString.prefix(8).lowercased() } // socket paths must stay short
    static let dir: String = {
        let d = NSHomeDirectory() + "/.desklink"
        try? FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return d
    }()

    init(_ c: Connection) { self.c = c; windows = c.windows }

    struct Failure: LocalizedError { let text: String; var errorDescription: String? { text } }
    struct Output { let status: Int32, out: Data, err: String }

    private var base: [String] {
        var a = ["-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=3", "-o", "ConnectTimeout=12", "-o", "NumberOfPasswordPrompts=3",
                 "-o", "Ciphers=^aes128-gcm@openssh.com", "-o", "ForwardX11=no", "-o", "ForwardAgent=no", "-o", "StrictHostKeyChecking=ask",
                 "-o", "ControlPath=\(control)"]
        if c.port != 22 { a += ["-o", "Port=\(c.port)"] }
        if !c.user.isEmpty { a += ["-o", "User=\(c.user)"] }
        if !c.keyFile.isEmpty { a += ["-o", "IdentityFile=\"\(c.keyFile)\"", "-o", "IdentitiesOnly=yes"] }
        return a
    }

    /// ssh asks this app for passwords and host-key decisions (see Askpass).
    private func environment() -> [String: String] {
        var e = ProcessInfo.processInfo.environment
        e["SSH_ASKPASS"] = Bundle.main.executablePath
        e["SSH_ASKPASS_REQUIRE"] = "force"
        e["DESKLINK_ASKPASS"] = c.id.uuidString
        e["DESKLINK_NAME"] = c.name
        e["DESKLINK_TRIED"] = NSTemporaryDirectory() + "desklink-" + UUID().uuidString // one per attempt
        return e
    }

    func process(_ command: String, tool: String = "/usr/bin/ssh", args: [String]? = nil) -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args ?? base + ["-T", "--", c.host, command]
        p.environment = environment()
        return p
    }

    /// Opens the shared connection the other commands ride on; asks for a password if needed.
    func connect() async throws {
        if await run(tool: "/usr/bin/ssh", args: base + ["-O", "check", "--", c.host]).status == 0 { return }
        try? FileManager.default.removeItem(atPath: control)
        // The master goes to the background and keeps its output open, so its messages go to a file, not a pipe.
        let log = NSTemporaryDirectory() + "desklink-" + UUID().uuidString
        FileManager.default.createFile(atPath: log, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: log) }
        let p = process("", args: base + ["-M", "-N", "-f", "-o", "ControlPersist=600", "--", c.host])
        let h = FileHandle(forWritingAtPath: log)
        p.standardInput = FileHandle.nullDevice; p.standardOutput = FileHandle.nullDevice; p.standardError = h
        try await withTaskCancellationHandler { try await Self.finish(p) } onCancel: { if p.isRunning { p.terminate() } }
        if p.terminationStatus != 0 {
            throw Failure(text: Self.explain((try? String(contentsOfFile: log, encoding: .utf8)) ?? "", c))
        }
    }

    func disconnect() {
        let p = process("", args: base + ["-O", "exit", "--", c.host])
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try? p.run()
    }

    /// Runs a process to its end. (waitUntilExit on a background thread can miss a quick exit and wait forever.)
    static func finish(_ p: Process) async throws {
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
            p.terminationHandler = { _ in k.resume() }
            do { try p.run() } catch { p.terminationHandler = nil; k.resume(throwing: error) }
        }
    }

    func run(_ command: String = "", tool: String = "/usr/bin/ssh", args: [String]? = nil, input: Data? = nil) async -> Output {
        let p = process(command, tool: tool, args: args)
        let o = Pipe(), e = Pipe(), i = Pipe()
        p.standardOutput = o; p.standardError = e
        p.standardInput = input == nil ? FileHandle.nullDevice : i
        async let out = Self.readAll(o), err = Self.readAll(e)
        if let input { DispatchQueue.global().async { try? i.fileHandleForWriting.write(contentsOf: input); try? i.fileHandleForWriting.close() } }
        do { try await Self.finish(p) } catch {
            try? o.fileHandleForWriting.close(); try? e.fileHandleForWriting.close() // so the readers end
            _ = await (out, err)
            return Output(status: -1, out: Data(), err: error.localizedDescription)
        }
        let (a, b) = await (out, err)
        return Output(status: p.terminationStatus, out: a, err: String(decoding: b, as: UTF8.self))
    }

    private static func readAll(_ p: Pipe) async -> Data {
        await withCheckedContinuation { k in DispatchQueue.global().async { k.resume(returning: (try? p.fileHandleForReading.readToEnd()) ?? Data()) } }
    }

    /// `desklink <arguments>` on the remote computer.
    func host(_ args: String) async throws -> Data {
        let r = await run(windows && args == "info" ? "cmd /c \"if exist %ProgramData%\\DeskLink\\desklink.exe (%ProgramData%\\DeskLink\\desklink.exe info) else echo none\"" : command(args))
        if r.status == 127 || r.status == 126 || windows && r.out.starts(with: Data("none".utf8)) { throw NeedsSetup() } // PowerShell turns every exit code into 1
        guard r.status == 0 else { throw Failure(text: Self.lastLine(r.err) ?? "The remote computer stopped answering.") }
        return r.out
    }
    struct NeedsSetup: Error {}
    static func lastLine(_ err: String) -> String? {
        err.split(whereSeparator: \.isNewline).last.map { $0.replacingOccurrences(of: "desklink: ", with: "") }
    }

    /// Which of the two this is. Asked at every connection, since a PC can hold both.
    func look() async { windows = String(decoding: await run("cmd /c \"ver\"").out, as: UTF8.self).contains("Microsoft Windows") }

    /// Folder listing; Windows gets the path in hex, which no shell there can misread.
    func list(_ path: String) async throws -> Data {
        try await host("ls " + (windows ? path.utf8.map { String(format: "%02x", $0) }.joined() : shellQuote(path)))
    }
    func downloads() async -> String? {
        let r = await run(windows ? Self.onWindows("downloads") : "mkdir -p ~/Downloads && cd ~/Downloads && pwd")
        let d = String(decoding: r.out, as: UTF8.self).trimmingCharacters(in: .newlines)
        return r.status == 0 && d != "" ? d : nil
    }

    // Transfers use a connection of their own, so a big file never holds up the picture.
    func scp(_ from: [String], to: String) -> Process {
        let a = ["/usr/bin/scp"] + base.map { $0.hasPrefix("ControlPath=") ? "ControlPath=none" : $0 } + ["-r", "-p", "-q", "--"] + from + [to]
        return process("", tool: "/bin/sh", args: ["-c", "exec " + a.map(shellQuote).joined(separator: " ")]) // a shell only for shellQuote's sake
    }
    /// A remote path for scp. It looks for wildcards in what it fetches, so those are switched off there, but not in where it puts things.
    func remotePath(_ p: String, fetch: Bool) -> String {
        let host = c.host.contains(":") ? "[\(c.host)]" : c.host
        return host + ":" + (!fetch ? p : p.reduce(into: "") { if "*?[]\\{}".contains($1) { $0 += "\\" }; $0.append($1) })
    }

    static func explain(_ err: String, _ c: Connection) -> String {
        let has = { (s: String) in err.localizedCaseInsensitiveContains(s) }
        if has("REMOTE HOST IDENTIFICATION HAS CHANGED") {
            return "The identity of \(c.host) has changed since you last connected. If you didn't reinstall it, someone may be intercepting the connection. If you did, run: ssh-keygen -R \(c.host)"
        }
        if has("Permission denied") { return "\(c.name) didn't accept the sign-in. Check the user name, password or key." }
        if has("Could not resolve") { return "There is no computer called \(c.host) on this network." }
        if has("timed out") || has("No route") || has("is down") || has("unreachable") {
            return "\(c.host) isn't answering. Is it on, and is Tailscale or your VPN connected? A Windows PC also needs its OpenSSH Server turned on."
        }
        if has("refused") { return "\(c.host) is on, but its SSH server isn't running. On Ubuntu: sudo apt install openssh-server. On Windows: add “OpenSSH Server” under Settings ▸ System ▸ Optional features, then start it in Services." }
        if has("Host key verification failed") { return "The connection was cancelled because the computer wasn't trusted." }
        return err.split(separator: "\n").last.map(String.init) ?? "Couldn't connect to \(c.host)."
    }
}

/// Always plain ASCII: Process rewrites é as e + ´ in arguments, which names another file on the remote computer.
func shellQuote(_ s: String) -> String {
    if s.utf8.allSatisfy({ $0 < 128 }) { return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    return "\"$(printf '" + s.utf8.map { String(format: "\\%03o", $0) }.joined() + "')\""
}

// MARK: - Passwords

enum Keychain {
    private static func query(_ account: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "com.mymaclab.desklink", kSecAttrAccount: account]
    }
    static func get(_ account: String) -> String? {
        var q = query(account); q[kSecReturnData] = true
        var r: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &r) == errSecSuccess, let d = r as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
    static func set(_ account: String, _ value: String?) {
        SecItemDelete(query(account) as CFDictionary)
        guard let value else { return }
        var q = query(account); q[kSecValueData] = Data(value.utf8)
        SecItemAdd(q as CFDictionary, nil)
    }
}

/// ssh runs this app again as its askpass program: argument 1 is the question, the answer goes to stdout.
enum Askpass {
    static func main() -> Never {
        let env = ProcessInfo.processInfo.environment
        let id = env["DESKLINK_ASKPASS"] ?? "", name = env["DESKLINK_NAME"] ?? "the computer"
        let prompt = CommandLine.arguments.dropFirst().joined(separator: " ")
        let hostKey = prompt.contains("(yes/no"), account = prompt.contains("passphrase") ? id + "/passphrase" : id
        let tried = (env["DESKLINK_TRIED"] ?? "/dev/null") + (prompt.contains("passphrase") ? "-key" : "")
        let again = FileManager.default.fileExists(atPath: tried)
        if !hostKey {
            FileManager.default.createFile(atPath: tried, contents: nil)
            if !again, let saved = Keychain.get(account) { answer(saved) }
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let a = NSAlert()
        a.icon = NSImage(contentsOfFile: Bundle.main.path(forResource: "AppIcon", ofType: "icns") ?? "")
        app.activate(ignoringOtherApps: true)
        if hostKey {
            a.messageText = "Trust \(name)?"
            let print = prompt.components(separatedBy: .whitespacesAndNewlines).first { $0.hasPrefix("SHA256:") } ?? ""
            a.informativeText = "This is the first connection to this computer. Its fingerprint is:\n\n\(print)\n\nTo check it, run this on the remote computer:\nssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub"
            a.addButton(withTitle: "Trust and Connect"); a.addButton(withTitle: "Cancel")
            answer(a.runModal() == .alertFirstButtonReturn ? "yes" : "no")
        }
        a.messageText = again ? "That didn't work. Try again." : "Sign in to \(name)"
        a.informativeText = prompt.trimmingCharacters(in: .whitespaces)
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 28, width: 260, height: 24))
        let save = NSButton(checkboxWithTitle: "Remember in Keychain", target: nil, action: nil)
        save.frame = NSRect(x: 0, y: 0, width: 260, height: 20)
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 54))
        box.addSubview(field); box.addSubview(save)
        a.accessoryView = box
        a.addButton(withTitle: "Sign In"); a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = field
        guard a.runModal() == .alertFirstButtonReturn else { exit(1) }
        Keychain.set(account, save.state == .on ? field.stringValue : nil)
        answer(field.stringValue)
    }
    private static func answer(_ s: String) -> Never { print(s); exit(0) }
}
