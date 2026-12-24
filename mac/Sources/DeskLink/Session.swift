import AppKit
import Combine
import Compression
import CoreMedia

/// One open desktop: the ssh process that carries it, and everything sent to and received from it.
final class Session: ObservableObject, @unchecked Sendable {
    enum State: Equatable { case connecting, live, reconnecting, ended(String) }
    struct Stats { var fps = 0, mbps = 0.0, ping = 0.0 }
    struct Hello: Decodable { var encoder: String; var monitors: [[Int]]; var modes: [[Int]]; var anySize: Bool; var monitor: Int }

    let ssh: SSH
    let display: String
    let canvas = Canvas()
    let sound = Sound()
    @Published var state = State.connecting
    @Published var size = CGSize(width: 1280, height: 800)
    @Published var hello: Hello?
    @Published var stats = Stats()
    @Published var toast: String?
    @Published var recorder: Recorder?
    @Published var micOn = false
    @Published var prefs: Prefs { didSet { if prefs != oldValue { applyPrefs(oldValue) } } }
    var onCursor: ((NSCursor?) -> Void)?
    var onLive: (() -> Void)?
    var pictureScale: CGFloat = 1

    private var process: Process?
    private var outFD: Int32 = -1
    private let writeQueue = DispatchQueue(label: "desklink.write", qos: .userInteractive)
    private var closing = false
    private var retry = 0
    private var pasteCount = -1
    private var timer: Timer?
    private var bytes = 0, framesSeen = 0 // since the last tick; stream thread writes, main reads (statistics only)
    // Stream thread only:
    private let decoder = Decoder()
    private var format: CMVideoFormatDescription?
    private var parameterSets: [Data] = []
    private var needKey = true
    private var rects: [PixelRect] = []
    private var pixelSize = CGSize.zero

    init(_ c: Connection, display: String, ssh: SSH) {
        self.ssh = ssh; self.display = display; prefs = c.prefs
        decoder.onFrame = { [unowned self] in canvas.apply($0, rects) } // decode() is synchronous, so rects belong to this frame
    }

    // MARK: Connection

    func start() {
        Task { @MainActor in
            do {
                try await ssh.connect()
                guard !closing else { return }
                try open()
            } catch { failed(error.localizedDescription, fatal: retry == 0) }
        }
    }

    private func open() throws {
        let p = ssh.process(ssh.command("attach \(display)"))
        let i = Pipe(), o = Pipe(), e = Pipe()
        p.standardInput = i; p.standardOutput = o; p.standardError = e
        let ended = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in ended.signal() }
        try p.run()
        process = p
        // Our own copies, so the Pipe objects can go.
        let input = dup(o.fileHandleForReading.fileDescriptor), output = dup(i.fileHandleForWriting.fileDescriptor), errors = dup(e.fileHandleForReading.fileDescriptor)
        for fd in [input, output, errors] { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) } // a later ssh must not hold them open
        _ = fcntl(output, F_SETNOSIGPIPE, 1)
        try? i.fileHandleForWriting.close(); try? o.fileHandleForReading.close(); try? e.fileHandleForReading.close()
        writeQueue.sync { outFD = output }
        Thread { [self] in
            Thread.current.qualityOfService = .userInteractive
            read(from: input)
            Darwin.close(input)
            let text = String(decoding: (try? FileHandle(fileDescriptor: errors, closeOnDealloc: true).readToEnd()) ?? Data(), as: UTF8.self)
            ended.wait()
            writeQueue.sync { if outFD == output { outFD = -1 }; Darwin.close(output) }
            DispatchQueue.main.async { self.streamEnded(p.terminationStatus, text) }
        }.start()
    }

    private var hostError: String? // why a Windows PC gave up
    private func streamEnded(_ status: Int32, _ err: String) {
        timer?.invalidate()
        guard !closing else { return }
        if let hostError { failed(hostError, fatal: true); self.hostError = nil }
        else if status == 0 { state = .ended("The desktop has ended."); finish() }
        else if status == 255 || ssh.windows && err.isEmpty { failed(err, fatal: false) } // the connection, not the desktop
        else { failed(SSH.lastLine(err) ?? "The desktop stopped answering.", fatal: true) }
    }

    private func failed(_ text: String, fatal: Bool) {
        guard !closing else { return }
        if fatal { state = .ended(text); finish(); return }
        state = .reconnecting
        retry += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + min(pow(2, Double(retry - 1)), 10)) { [weak self] in
            guard let self, !self.closing else { return }
            self.start()
        }
    }

    private func finish() { timer?.invalidate(); recorder?.stop(); recorder = nil; sound.stop() }

    func close() {
        guard !closing else { return }
        saveThumbnail()
        if prefs.lockOnClose { send(packet("l")) }
        closing = true
        finish()
        let p = process
        writeQueue.async { [self] in // after everything already queued; the host lets go of all keys when its input ends
            if outFD >= 0 { shutdown(); }
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) { if p?.isRunning == true { p?.terminate() } }
        }
    }
    private func shutdown() { let null = Darwin.open("/dev/null", O_WRONLY | O_CLOEXEC); dup2(null, outFD); Darwin.close(null) }

    func send(_ d: Data) {
        writeQueue.async { [self] in
            guard outFD >= 0 else { return }
            d.withUnsafeBytes { b in
                var p = b.baseAddress!, n = b.count
                while n > 0 {
                    let r = Darwin.write(outFD, p, n)
                    if r < 0 && errno == EINTR { continue }
                    if r <= 0 { return } // the reader notices the end of the connection
                    p += r; n -= r
                }
            }
        }
    }

    // MARK: Receiving (stream thread)

    private func read(from fd: Int32) {
        func fill(_ n: Int) -> Data? {
            var d = Data(count: n)
            let ok = d.withUnsafeMutableBytes { b -> Bool in
                var got = 0
                while got < n {
                    let r = Darwin.read(fd, b.baseAddress! + got, n - got)
                    if r < 0 && errno == EINTR { continue }
                    if r <= 0 { return false }
                    got += r
                }
                return true
            }
            return ok ? d : nil
        }
        needKey = true
        while let h = fill(5) {
            let n = h.prefix(4).reduce(0) { $0 << 8 | Int($1) }
            guard n <= 64 << 20, let body = n == 0 ? Data() : fill(n) else { return }
            bytes += n + 5
            autoreleasepool { handle(Character(UnicodeScalar(h[4])), body) }
        }
    }

    private func handle(_ type: Character, _ d: Data) {
        d.withUnsafeBytes { raw in
            var r = Reader(raw)
            switch type {
            case "S":
                guard let w = r.u16(), let h = r.u16(), w > 0, h > 0, w <= 16384, h <= 16384 else { return }
                pixelSize = CGSize(width: w, height: h)
                canvas.resize(w, h); needKey = true
                let s = pixelSize
                DispatchQueue.main.async { self.gotSize(s) }
            case "H":
                if let h = try? JSONDecoder().decode(Hello.self, from: d) { DispatchQueue.main.async { self.hello = h } }
            case "V":
                guard let seq = r.u32(), let n = r.u16(), let key = r.u8(), r.u8() != nil else { return }
                send(packet("a", be32(seq)))
                rects = []
                for _ in 0..<n { guard let x = r.rect(in: pixelSize) else { return }; rects.append(x) }
                framesSeen += 1
                let nals = nalUnits(Data(raw[r.i...]))
                if key == 1 {
                    let sets = nals.filter { [7, 8].contains(($0.first ?? 0) & 0x1F) }
                    if sets != parameterSets || format == nil || needKey, let f = videoFormat(nals) { format = f; parameterSets = sets; decoder.configure(f) }
                    needKey = false
                }
                guard !needKey, let format, let sb = sampleBuffer(nals, format) else { return }
                if !decoder.decode(sb) { needKey = true; send(packet("K")) } // e.g. the Mac slept
            case "L":
                guard let seq = r.u32(), let rect = r.rect(in: pixelSize) else { return }
                send(packet("a", be32(seq)))
                if let px = inflate(raw[r.i...], rect.w * rect.h * 4) { canvas.apply(px, rect); framesSeen += 1 }
            case "C":
                guard let w = r.u16(), let h = r.u16(), let hx = r.u16(), let hy = r.u16(), w > 0, h > 0, w <= 256, h <= 256, r.left == w * h * 4 else { return }
                let px = Data(raw[r.i...])
                DispatchQueue.main.async { self.gotCursor(px, w, h, hx, hy) }
            case "A": sound.play(d)
            case "P": sound.play(d, raw: true)
            case "E": let t = String(decoding: d, as: UTF8.self); DispatchQueue.main.async { self.hostError = t }
            case "T": DispatchQueue.main.async { self.gotClipboard(String(decoding: d, as: UTF8.self), nil) }
            case "I": DispatchQueue.main.async { self.gotClipboard(nil, d) }
            case "Q":
                guard d.count == 8 else { return }
                let ms = Double(DispatchTime.now().uptimeNanoseconds &- raw.loadUnaligned(as: UInt64.self)) / 1e6
                DispatchQueue.main.async { self.stats.ping = ms }
            default: break // from a newer host
            }
        }
    }

    // MARK: On the main thread

    private func gotSize(_ s: CGSize) {
        if recorder != nil && s != size { stopRecording() } // a film has one size
        size = s
        guard state != .live else { return }
        state = .live; retry = 0
        sendAll()
        pasteCount = -1
        onLive?()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.saveThumbnail() }
    }

    private func tick() {
        stats.fps = framesSeen; stats.mbps = Double(bytes) * 8 / 1e6
        framesSeen = 0; bytes = 0
        send(packet("q", withUnsafeBytes(of: DispatchTime.now().uptimeNanoseconds) { [UInt8]($0) }))
    }

    private func option(_ k: Int, _ v: Int) { send(packet("o", [UInt8(k)] + be32(v))) }

    private func sendAll() {
        option(1, prefs.quality); option(2, prefs.fps); option(3, prefs.maxMbps == 0 ? 60000 : prefs.maxMbps * 1000)
        option(4, prefs.sound ? 1 : 0); option(6, prefs.lossless ? 1 : 0)
    }

    private func applyPrefs(_ old: Prefs) {
        sendAll()
        if !prefs.sound { sound.stop() }
        if prefs.viewOnly { send(packet("x")) }
        if var c = Store.shared.connections.first(where: { $0.id == ssh.c.id }) { c.prefs = prefs; Store.shared.update(c) }
    }

    func requestSize(_ w: Int, _ h: Int) { send(packet("r", be16(min(w, 5120)) + be16(min(h, 2880)))) }
    func chooseMonitor(_ i: Int) { option(5, i) }

    private func gotCursor(_ px: Data, _ w: Int, _ h: Int, _ hx: Int, _ hy: Int) {
        guard let p = CGDataProvider(data: px as CFData),
              let cg = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                               bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: p, decode: nil,
                               shouldInterpolate: true, intent: .defaultIntent) else { return }
        let k = min(max(pictureScale, 0.6), 2) // as big as the picture shows it, but never too small to see
        onCursor?(NSCursor(image: NSImage(cgImage: cg, size: NSSize(width: CGFloat(w) * k, height: CGFloat(h) * k)),
                           hotSpot: NSPoint(x: CGFloat(min(hx, w - 1)) * k, y: CGFloat(min(hy, h - 1)) * k)))
    }

    /// Mac → remote. Called when the window becomes active and while it is.
    func syncClipboard() {
        let pb = NSPasteboard.general
        guard state == .live, prefs.clipboard, !prefs.viewOnly, pb.changeCount != pasteCount else { return }
        pasteCount = pb.changeCount
        // Password managers mark what they copy; that never leaves the Mac by itself.
        let types = pb.types?.map(\.rawValue) ?? []
        if types.contains(where: { ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType"].contains($0) }) { return }
        if let s = pb.string(forType: .string), !s.isEmpty { send(packet("t", Data(s.utf8))) }
        else if let png = pb.data(forType: .png) ?? pb.data(forType: .tiff).flatMap({ NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:]) }),
                png.count < 60 << 20 { send(packet("i", png)) }
    }

    private func gotClipboard(_ text: String?, _ png: Data?) {
        guard prefs.clipboard else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        if let text { pb.setString(text, forType: .string) } else if let png { pb.setData(png, forType: .png) }
        pasteCount = pb.changeCount
    }

    func typeClipboard() {
        guard let s = NSPasteboard.general.string(forType: .string) else { return }
        send(packet("u", s.unicodeScalars.prefix(20000).flatMap { be32(Int($0.value)) }))
    }

    /// Presses keys together, by X keycode (evdev + 8).
    func press(_ keys: [Int]) {
        for k in keys { send(packet("k", be16(k) + [1])) }
        for k in keys.reversed() { send(packet("k", be16(k) + [0])) }
    }

    func lock() { send(packet("l")) }

    func toggleMic() {
        if micOn { sound.stopMic(); send(packet("c")); micOn = false; return }
        sound.startMic { [weak self] in self?.send(packet("c", $0)) } done: { [weak self] ok in
            self?.micOn = ok
            if !ok { self?.say("Allow the microphone in System Settings ▸ Privacy & Security.") }
        }
    }

    func say(_ s: String) {
        toast = s
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in if self?.toast == s { self?.toast = nil } }
    }

    // MARK: Pictures and films

    private static func newFile(_ dir: FileManager.SearchPathDirectory, _ ext: String) -> URL {
        let d = FileManager.default.urls(for: dir, in: .userDomainMask)[0].appendingPathComponent("DeskLink")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return d.appendingPathComponent("DeskLink \(f.string(from: Date())).\(ext)")
    }

    func screenshot() {
        guard let cg = canvas.image(), let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else { return }
        let u = Self.newFile(.picturesDirectory, "png")
        do { try png.write(to: u); say("Saved to Pictures ▸ DeskLink") } catch { say(error.localizedDescription) }
    }

    func toggleRecording() {
        if recorder != nil { stopRecording(); return }
        guard state == .live else { return }
        recorder = Recorder(canvas, size, Self.newFile(.moviesDirectory, "mp4"))
        if recorder == nil { say("Couldn't start recording.") }
    }
    private func stopRecording() { recorder?.stop(); recorder = nil; say("Saved to Movies ▸ DeskLink") }

    private func saveThumbnail() {
        guard state == .live, let cg = canvas.image() else { return }
        let id = ssh.c.id
        DispatchQueue.global(qos: .utility).async {
            let w = 640, h = max(1, cg.height * w / cg.width)
            guard let g = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return }
            g.interpolationQuality = .high; g.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            guard let small = g.makeImage() else { return }
            try? NSBitmapImageRep(cgImage: small).representation(using: .jpeg, properties: [.compressionFactor: 0.8])?.write(to: Store.thumb(id), options: .atomic)
            DispatchQueue.main.async { Store.shared.objectWillChange.send() }
        }
    }
}

/// zlib data of a known size.
func inflate(_ d: Slice<UnsafeRawBufferPointer>, _ size: Int) -> Data? {
    guard d.count > 6, size > 0, size <= 64 << 20 else { return nil }
    var out = Data(count: size)
    let src = UnsafeRawBufferPointer(rebasing: d)
    let n = out.withUnsafeMutableBytes { // Compression wants the raw deflate stream: skip zlib's 2-byte header
        compression_decode_buffer($0.bindMemory(to: UInt8.self).baseAddress!, size, src.bindMemory(to: UInt8.self).baseAddress! + 2, src.count - 2, nil, COMPRESSION_ZLIB)
    }
    return n == size ? out : nil
}
