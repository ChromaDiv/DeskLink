import AppKit
import Combine

enum ViewMode: String, Codable, CaseIterable { case match, fit, actual }

struct Prefs: Codable, Equatable {
    var mode = ViewMode.match
    var retina = false
    var quality = 70
    var fps = 60
    var maxMbps = 0          // 0: as fast as the link allows
    var lossless = true
    var sound = true
    var clipboard = true
    var commandIsControl = true
    var sendShortcuts = true
    var systemShortcuts = false
    var viewOnly = false
    var stats = false
    var lockOnClose = false
}

struct Connection: Codable, Identifiable, Equatable {
    var id = UUID()
    var name = ""
    var host = ""
    var user = ""
    var port = 22
    var keyFile = ""
    var windows = false      // learned when connecting: a Windows PC speaks another shell
    var mac = ""             // learned from the computer, for Wake
    var lastDisplay = ""
    var reopenLast = false   // skip the desktop list while the last one still runs
    var used = Date.distantPast
    var prefs = Prefs()

    var subtitle: String { (user.isEmpty ? "" : user + "@") + host + (port == 22 ? "" : ":\(port)") }
    /// A leading dash would be read as an ssh option.
    var valid: Bool {
        !host.isEmpty && !host.hasPrefix("-") && !user.hasPrefix("-") && (1...65535).contains(port)
            && !(host + user).contains { $0.isWhitespace || $0 == "\"" || $0 == "'" || $0 == "/" }
    }
}

final class Store: ObservableObject {
    static let shared = Store()
    @Published var connections: [Connection] = [] { didSet { save() } }
    static let folder: URL = {
        let u = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("DeskLink")
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return u
    }()
    private let file = Store.folder.appendingPathComponent("connections.json")
    private var loading = true

    init() {
        if let d = try? Data(contentsOf: file) {
            if let c = Self.decode(d) { connections = c }
            else { try? FileManager.default.copyItem(at: file, to: file.appendingPathExtension("unreadable")) } // never overwrite what we can't read
        }
        loading = false
    }

    /// Saved settings are laid over the defaults, so options added in later versions don't lose the old ones.
    static func decode(_ d: Data) -> [Connection]? {
        guard let list = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]],
              let blank = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(Connection())) as? [String: Any] else { return nil }
        let merged = list.map { saved -> [String: Any] in
            var c = blank.merging(saved) { $1 }
            c["prefs"] = (blank["prefs"] as! [String: Any]).merging(saved["prefs"] as? [String: Any] ?? [:]) { $1 }
            return c
        }
        guard let m = try? JSONSerialization.data(withJSONObject: merged) else { return nil }
        return try? JSONDecoder().decode([Connection].self, from: m)
    }

    private func save() {
        guard !loading, let d = try? JSONEncoder().encode(connections) else { return }
        try? d.write(to: file, options: .atomic)
    }

    func update(_ c: Connection) {
        if let i = connections.firstIndex(where: { $0.id == c.id }) { connections[i] = c } else { connections.append(c) }
    }
    func remove(_ c: Connection) {
        connections.removeAll { $0.id == c.id }
        Keychain.set(c.id.uuidString, nil); Keychain.set(c.id.uuidString + "/passphrase", nil)
        try? FileManager.default.removeItem(at: Self.thumb(c.id))
    }
    static func thumb(_ id: UUID) -> URL { folder.appendingPathComponent(id.uuidString + ".jpg") }
}
