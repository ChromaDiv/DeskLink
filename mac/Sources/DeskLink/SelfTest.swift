import AVFoundation
import Foundation

/// `DeskLink --selftest`, run by build-app.sh. precondition stays on in release builds.
func selfTest() {
    // Messages: bounds are enforced
    precondition(packet("m", be16(258) + be16(3)) == Data([0, 0, 0, 4, 109, 1, 2, 0, 3]))
    let size = CGSize(width: 100, height: 50)
    func rect(_ v: [Int]) -> PixelRect? { v.flatMap(be16).withUnsafeBytes { var r = Reader($0); return r.rect(in: size) } }
    precondition(rect([10, 10, 90, 40]) == PixelRect(x: 10, y: 10, w: 90, h: 40))
    precondition(rect([10, 10, 91, 40]) == nil && rect([0, 0, 0, 5]) == nil && rect([1, 2]) == nil)
    precondition(nalUnits(Data([0, 0, 0, 1, 7, 9, 0, 0, 1, 8, 0, 0, 0, 1, 5])) == [Data([7, 9]), Data([8]), Data([5])])

    // zlib of 64 zero bytes, right and wrong sizes
    let z: [UInt8] = [0x78, 0x01, 0x63, 0x60, 0xA0, 0x0C, 0x00, 0x00, 0x00, 0x40, 0x00, 0x01]
    z.withUnsafeBytes { precondition(inflate($0[0...], 64) == Data(count: 64) && inflate($0[0...], 65) == nil) }

    // Keys: a few by hand, and no two Mac keys on one X key
    precondition(xKeycode[0] == 38 && xKeycode[49] == 65 && xKeycode[36] == 36 && xKeycode[53] == 9 && xKeycode[51] == 22 && xKeycode[123] == 113 && xKeycode[44] == 61 && xKeycode[109] == 76 && xKeycode[82] == 90)
    precondition(Set(xKeycode.values).count == xKeycode.count)

    // Canvas: exact pixels land where they should
    let c = Canvas(); c.resize(8, 4)
    c.apply(Data(repeating: 0, count: 8 * 4 * 4), PixelRect(x: 0, y: 0, w: 8, h: 4))
    c.apply(Data([1, 2, 3, 255, 4, 5, 6, 255]), PixelRect(x: 3, y: 2, w: 2, h: 1))
    let d = c.image()!.dataProvider!.data! as Data
    precondition(Array(d[(2 * 8 + 3) * 4 ..< (2 * 8 + 5) * 4]) == [1, 2, 3, 255, 4, 5, 6, 255] && d[(2 * 8 + 5) * 4] == 0)

    // Sound: a tone survives Opus
    let f = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
    let tone = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: 8820)!; tone.frameLength = 8820
    for i in 0..<8820 { tone.floatChannelData![0][i] = sinf(Float(i) * 0.06) * 0.5 }
    let packets = Sound.encode(tone, Sound.encoder(from: f)!), s = Sound()
    precondition(packets.count >= 5)
    let loud = packets.compactMap { s.decode($0) }.map { b in (0..<Int(b.frameLength)).map { abs(b.floatChannelData![0][$0]) }.max() ?? 0 }.max() ?? 0
    precondition(loud > 0.2, "Opus gave \(loud)")
    // Sound carries on after macOS stops the engine, as it does when the output device changes
    for _ in 0..<3 { s.play(Data(count: 3840), raw: true); s.queue.sync { s.engine?.stop() } }
    s.stop(); s.queue.sync {}

    // Sharing: the chosen folder can be read and written, the one next to it cannot
    let top = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath().path.replacingOccurrences(of: "/var/", with: "/private/var/", options: .anchored) + "/desklink-" + UUID().uuidString
    for d in ["/a \"b", "/c"] { try! FileManager.default.createDirectory(atPath: top + d, withIntermediateDirectories: true); try! "x".write(toFile: top + d + "/f", atomically: false, encoding: .utf8) }
    func confined(_ tool: String, _ arg: String) -> Bool {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec"); p.arguments = ["-p", Transfers.confine(top + "/a \"b"), tool, arg]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice; p.currentDirectoryURL = URL(fileURLWithPath: "/")
        try! p.run(); p.waitUntilExit(); return p.terminationStatus == 0
    }
    precondition(confined("/bin/ls", top + "/a \"b") && confined("/bin/cat", top + "/a \"b/f") && confined("/usr/bin/touch", top + "/a \"b/new"))
    precondition(!confined("/bin/ls", top + "/c") && !confined("/bin/cat", top + "/c/f") && !confined("/usr/bin/touch", top + "/c/new"))
    try! FileManager.default.removeItem(atPath: top)

    // Settings: options missing from an older file get their defaults, and nothing saved is lost
    var one = Connection(name: "a", host: "h"); one.prefs.quality = 30
    var list = try! JSONSerialization.jsonObject(with: JSONEncoder().encode([one])) as! [[String: Any]]
    var p = list[0]["prefs"] as! [String: Any]; p["fps"] = nil; list[0]["prefs"] = p; list[0]["reopenLast"] = nil
    precondition(Store.decode(try! JSONSerialization.data(withJSONObject: list)) == [one])

    // Addresses that could be read as ssh options, or break quoting, are refused
    for bad in ["", "-oProxyCommand=x", "a b", "a\"b"] { precondition(!Connection(host: bad).valid) }
    precondition(Connection(host: "fe80::1").valid && Connection(host: "my-pc", user: "ubuntu").valid)
    precondition(shellQuote("it's") == "'it'\\''s'")
    precondition(shellQuote("a é") == "\"$(printf '\\141\\040\\303\\251')\"")
    precondition(SSH(Connection(host: "h")).remotePath("/a [1]*", fetch: true) == "h:/a \\[1\\]\\*")
    precondition(parseSize("1600 × 1000")! == (1600, 1000) && parseSize("9x9") == nil)
    precondition(magicPacket("02:00:17:04:fd:ab")!.count == 102 && magicPacket("x") == nil)
    precondition(Nearby.sshHosts("Host a *.b c\n  HostName x\nhost=d") == ["a", "c", "d"])
    print("self-test passed")
}
