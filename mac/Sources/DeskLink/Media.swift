import AVFoundation

/// Plays the remote computer's sound and, when asked, sends the microphone. 20 ms packets: Opus, or plain samples from Windows.
final class Sound: @unchecked Sendable {
    let queue = DispatchQueue(label: "desklink.sound", qos: .userInteractive)
    private(set) var engine: AVAudioEngine?
    private var node = AVAudioPlayerNode()
    private let pcm = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
    private lazy var decoder = AVAudioConverter(from: Self.opus(2), to: pcm)
    private var waiting = 0 // packets handed to the player and not yet heard
    private var mic: AVAudioEngine?

    static func opus(_ channels: UInt32) -> AVAudioFormat {
        var d = AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0,
                                            mFramesPerPacket: 960, mBytesPerFrame: 0, mChannelsPerFrame: channels, mBitsPerChannel: 0, mReserved: 0)
        return AVAudioFormat(streamDescription: &d)!
    }

    func decode(_ d: Data) -> AVAudioPCMBuffer? {
        guard let decoder, !d.isEmpty, d.count <= 4000, let out = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: 5760) else { return nil }
        let c = AVAudioCompressedBuffer(format: Self.opus(2), packetCapacity: 1, maximumPacketSize: 4000)
        d.copyBytes(to: c.data.assumingMemoryBound(to: UInt8.self), count: d.count)
        c.byteLength = UInt32(d.count); c.packetCount = 1
        c.packetDescriptions![0] = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(d.count))
        var given = false, err: NSError?
        decoder.convert(to: out, error: &err) { _, s in
            if given { s.pointee = .noDataNow; return nil }
            given = true; s.pointee = .haveData; return c
        }
        return err == nil && out.frameLength > 0 ? out : nil
    }

    func samples(_ d: Data) -> AVAudioPCMBuffer? { // 16-bit stereo, little endian
        let n = d.count / 4
        guard n > 0, n <= 5760, let b = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: AVAudioFrameCount(n)), let c = b.floatChannelData else { return nil }
        b.frameLength = AVAudioFrameCount(n)
        d.withUnsafeBytes { p in for i in 0..<n { for k in 0..<2 { c[k][i] = Float(Int16(littleEndian: p.loadUnaligned(fromByteOffset: i * 4 + k * 2, as: Int16.self))) / 32768 } } }
        return b
    }

    func play(_ d: Data, raw: Bool = false) {
        queue.async { [self] in
            guard let b = raw ? samples(d) : decode(d) else { return }
            if engine?.isRunning != true { // first sound, or the output device changed
                engine?.stop()
                let e = AVAudioEngine()
                node = AVAudioPlayerNode() // the old one still belongs to the old engine; attaching it again aborts the app
                e.attach(node); e.connect(node, to: e.mainMixerNode, format: pcm)
                guard (try? e.start()) != nil else { return }
                node.play(); engine = e; waiting = 0
            }
            if waiting > 12 { return } // over 240 ms behind: skip ahead rather than drift
            waiting += 1
            let n = node
            n.scheduleBuffer(b, completionCallbackType: .dataConsumed) { [weak self, weak n] _ in
                self?.queue.async { if let self, self.node === n { self.waiting -= 1 } }
            }
        }
    }

    func stop() { stopMic(); queue.async { [self] in node.stop(); engine?.stop(); engine = nil } }

    func startMic(_ send: @escaping (Data) -> Void, done: @escaping (Bool) -> Void) {
        AVCaptureDevice.requestAccess(for: .audio) { ok in
            DispatchQueue.main.async { [self] in
                let e = AVAudioEngine(), f = e.inputNode.outputFormat(forBus: 0)
                guard ok, f.sampleRate > 0, let enc = Self.encoder(from: f) else { return done(false) }
                e.inputNode.installTap(onBus: 0, bufferSize: 960, format: f) { b, _ in Self.encode(b, enc).forEach(send) }
                guard (try? e.start()) != nil else { return done(false) }
                mic = e; done(true)
            }
        }
    }
    func stopMic() { mic?.inputNode.removeTap(onBus: 0); mic?.stop(); mic = nil }

    static func encoder(from f: AVAudioFormat) -> AVAudioConverter? { AVAudioConverter(from: f, to: opus(1)) }

    static func encode(_ b: AVAudioPCMBuffer, _ enc: AVAudioConverter) -> [Data] {
        let out = AVAudioCompressedBuffer(format: enc.outputFormat, packetCapacity: 16, maximumPacketSize: max(enc.maximumOutputPacketSize, 1500))
        var given = false, err: NSError?
        enc.convert(to: out, error: &err) { _, s in
            if given { s.pointee = .noDataNow; return nil }
            given = true; s.pointee = .haveData; return b
        }
        guard err == nil, let pd = out.packetDescriptions else { return [] }
        return (0..<Int(out.packetCount)).map { Data(bytes: out.data + Int(pd[$0].mStartOffset), count: Int(pd[$0].mDataByteSize)) }
    }
}

/// Films the canvas at up to 30 pictures a second.
final class Recorder: @unchecked Sendable {
    private let writer: AVAssetWriter, input: AVAssetWriterInput, adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let timer: DispatchSourceTimer
    let started = Date()
    private let finished: () -> Void

    init?(_ canvas: Canvas, _ size: CGSize, _ url: URL) {
        let w = Int(size.width) & ~1, h = Int(size.height) & ~1
        guard let wr = try? AVAssetWriter(outputURL: url, fileType: .mp4) else { return nil }
        let i = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: w, AVVideoHeightKey: h])
        i.expectsMediaDataInRealTime = true
        let a = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: i, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h])
        guard wr.canAdd(i) else { return nil }
        wr.add(i)
        guard wr.startWriting() else { return nil }
        wr.startSession(atSourceTime: .zero)
        let q = DispatchQueue(label: "desklink.record", qos: .utility), t0 = CACurrentMediaTime()
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now(), repeating: 1.0 / 30)
        t.setEventHandler {
            guard i.isReadyForMoreMediaData, let pool = a.pixelBufferPool else { return }
            var b: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &b)
            if let b, canvas.copy(into: b) { a.append(b, withPresentationTime: CMTime(seconds: CACurrentMediaTime() - t0, preferredTimescale: 6000)) }
        }
        finished = { t.cancel(); q.sync { i.markAsFinished() }; wr.finishWriting { _ = a } }
        (writer, input, adaptor, timer) = (wr, i, a, t)
        t.resume()
    }

    func stop() { finished() }
}
