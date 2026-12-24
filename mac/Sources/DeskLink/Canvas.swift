import AppKit
import CoreVideo
import Metal
import QuartzCore

/// The remote screen as a GPU texture. Messages copy rectangles into it; each display refresh draws it scaled.
/// `apply…` calls come from the stream's thread, in order; drawing happens on its own queue and only ever
/// shows the newest picture.
final class Canvas: @unchecked Sendable {
    static let device = MTLCreateSystemDefaultDevice()!
    let layer = CAMetalLayer()
    private let queue = Canvas.device.makeCommandQueue()!
    private let pipeline: MTLRenderPipelineState
    private var cache: CVMetalTextureCache?
    private let lock = NSLock()
    private var texture: MTLTexture?
    private var scheduled = false
    private var place = SIMD4<Float>(0, 0, 1, 1) // where the picture sits in the view, 0…1, top-left origin
    private let drawQueue = DispatchQueue(label: "desklink.draw", qos: .userInteractive)
    private(set) var frames = 0

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct V { float4 pos [[position]]; float2 uv; };
    vertex V vs(uint i [[vertex_id]], constant float4 &r [[buffer(0)]]) {
        float2 p = float2(i & 1, i >> 1); V o; o.uv = p;
        float2 q = r.xy + p * r.zw; o.pos = float4(q.x * 2 - 1, 1 - q.y * 2, 0, 1); return o;
    }
    // Whole-number scales show exact pixels; others use Catmull-Rom, which keeps text crisper than plain blending.
    fragment float4 fs(V in [[stage_in]], texture2d<float> t [[texture(0)]]) {
        constexpr sampler near(filter::nearest), lin(filter::linear, address::clamp_to_edge);
        float2 size = float2(t.get_width(), t.get_height()), step = fwidth(in.uv) * size, scale = 1 / step;
        if (all(abs(scale - round(scale)) < 0.004) && all(scale > 0.99)) return float4(t.sample(near, in.uv).rgb, 1);
        if (any(step > 1.5)) { // shown much smaller: average
            float3 c = 0; for (int y = 0; y < 4; y++) for (int x = 0; x < 4; x++) c += t.sample(lin, in.uv + (float2(x, y) - 1.5) / 4 * step / size).rgb;
            return float4(c / 16, 1);
        }
        float2 p = in.uv * size, c = floor(p - 0.5) + 0.5, f = p - c;
        float2 w0 = f * (-0.5 + f * (1 - 0.5 * f)), w1 = 1 + f * f * (-2.5 + 1.5 * f), w2 = f * (0.5 + f * (2 - 1.5 * f)), w3 = f * f * (-0.5 + 0.5 * f);
        float2 w12 = w1 + w2, a = (c - 1) / size, b = (c + w2 / w12) / size, d = (c + 2) / size;
        float3 s = t.sample(lin, float2(b.x, a.y)).rgb * w12.x * w0.y + t.sample(lin, float2(a.x, b.y)).rgb * w0.x * w12.y
                 + t.sample(lin, b).rgb * w12.x * w12.y + t.sample(lin, float2(d.x, b.y)).rgb * w3.x * w12.y + t.sample(lin, float2(b.x, d.y)).rgb * w12.x * w3.y;
        float w = w12.x * w0.y + w0.x * w12.y + w12.x * w12.y + w3.x * w12.y + w12.x * w3.y;
        return float4(saturate(s / w), 1);
    }
    """

    init() {
        layer.device = Self.device
        layer.pixelFormat = .bgra8Unorm
        layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        layer.maximumDrawableCount = 3
        layer.displaySyncEnabled = false // show at once; the window server still avoids tearing
        layer.isOpaque = true
        layer.actions = ["bounds": NSNull(), "position": NSNull(), "contents": NSNull()]
        let lib = try! Self.device.makeLibrary(source: Self.shader, options: nil)
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = lib.makeFunction(name: "vs"); d.fragmentFunction = lib.makeFunction(name: "fs")
        d.colorAttachments[0].pixelFormat = .bgra8Unorm
        pipeline = try! Self.device.makeRenderPipelineState(descriptor: d)
        CVMetalTextureCacheCreate(nil, nil, Self.device, nil, &cache)
    }

    func resize(_ w: Int, _ h: Int) {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        d.usage = [.shaderRead]; d.storageMode = .shared
        lock.withLock { texture = Self.device.makeTexture(descriptor: d) }
    }

    /// Copies the changed rectangles of a decoded video frame.
    func apply(_ frame: CVPixelBuffer, _ rects: [PixelRect]) {
        let w = CVPixelBufferGetWidth(frame), h = CVPixelBufferGetHeight(frame)
        var ref: CVMetalTexture?
        guard let texture, let cache, CVMetalTextureCacheCreateTextureFromImage(nil, cache, frame, nil, .bgra8Unorm, w, h, 0, &ref) == kCVReturnSuccess,
              let ref, let src = CVMetalTextureGetTexture(ref), let cmd = queue.makeCommandBuffer(), let blit = cmd.makeBlitCommandEncoder() else { return }
        for r in rects {
            let rw = min(r.w, w - r.x, texture.width - r.x), rh = min(r.h, h - r.y, texture.height - r.y)
            guard rw > 0, rh > 0 else { continue }
            blit.copy(from: src, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(x: r.x, y: r.y, z: 0), sourceSize: .init(width: rw, height: rh, depth: 1),
                      to: texture, destinationSlice: 0, destinationLevel: 0, destinationOrigin: .init(x: r.x, y: r.y, z: 0))
        }
        blit.endEncoding()
        cmd.addCompletedHandler { _ in _ = (ref, frame) } // keep the frame until the GPU is done with it
        cmd.commit()
        frames += 1
        draw()
    }

    /// Exact pixels (BGRA) for one rectangle.
    func apply(_ pixels: Data, _ r: PixelRect) {
        guard let texture, pixels.count == r.w * r.h * 4, r.x + r.w <= texture.width, r.y + r.h <= texture.height,
              let buf = pixels.withUnsafeBytes({ Self.device.makeBuffer(bytes: $0.baseAddress!, length: pixels.count, options: .storageModeShared) }),
              let cmd = queue.makeCommandBuffer(), let blit = cmd.makeBlitCommandEncoder() else { return }
        blit.copy(from: buf, sourceOffset: 0, sourceBytesPerRow: r.w * 4, sourceBytesPerImage: pixels.count, sourceSize: .init(width: r.w, height: r.h, depth: 1),
                  to: texture, destinationSlice: 0, destinationLevel: 0, destinationOrigin: .init(x: r.x, y: r.y, z: 0))
        blit.endEncoding(); cmd.commit()
        draw()
    }

    /// Main thread: where the picture goes, in view points.
    func layout(view: CGSize, scale: CGFloat, picture: CGRect) {
        layer.contentsScale = scale
        let px = CGSize(width: max(1, (view.width * scale).rounded()), height: max(1, (view.height * scale).rounded()))
        lock.withLock {
            if layer.drawableSize != px { layer.drawableSize = px }
            place = SIMD4(Float(picture.minX / view.width), Float(picture.minY / view.height), Float(picture.width / view.width), Float(picture.height / view.height))
        }
        draw()
    }

    func draw() {
        guard lock.withLock({ () -> Bool in defer { scheduled = true }; return !scheduled }) else { return }
        drawQueue.async { [self] in
            guard let drawable = layer.nextDrawable() else { lock.withLock { scheduled = false }; return }
            let (t, p) = lock.withLock { () -> (MTLTexture?, SIMD4<Float>) in scheduled = false; return (texture, place) }
            render(t, p, to: drawable.texture) { $0.present(drawable) }
        }
    }

    private func render(_ t: MTLTexture?, _ rect: SIMD4<Float>, to target: MTLTexture, then: (MTLCommandBuffer) -> Void) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target; pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0.07, green: 0.075, blue: 0.085, alpha: 1)
        guard let cmd = queue.makeCommandBuffer(), let e = cmd.makeRenderCommandEncoder(descriptor: pass) else { return }
        if let t {
            var r = rect
            e.setRenderPipelineState(pipeline)
            e.setVertexBytes(&r, length: 16, index: 0); e.setFragmentTexture(t, index: 0)
            e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        e.endEncoding(); then(cmd); cmd.commit()
    }

    /// Copies the picture into a pixel buffer of its own size (for recordings).
    func copy(into b: CVPixelBuffer) -> Bool {
        guard let (cmd, t) = snapshotReady(), CVPixelBufferGetWidth(b) <= t.width, CVPixelBufferGetHeight(b) <= t.height else { return false }
        cmd.waitUntilCompleted()
        CVPixelBufferLockBaseAddress(b, []); defer { CVPixelBufferUnlockBaseAddress(b, []) }
        t.getBytes(CVPixelBufferGetBaseAddress(b)!, bytesPerRow: CVPixelBufferGetBytesPerRow(b),
                   from: MTLRegionMake2D(0, 0, CVPixelBufferGetWidth(b), CVPixelBufferGetHeight(b)), mipmapLevel: 0)
        return true
    }

    /// An empty command buffer behind everything queued so far: once it completes, the texture is safe to read.
    private func snapshotReady() -> (MTLCommandBuffer, MTLTexture)? {
        guard let t = lock.withLock({ texture }), let cmd = queue.makeCommandBuffer() else { return nil }
        cmd.commit()
        return (cmd, t)
    }

    func image() -> CGImage? {
        guard let (cmd, t) = snapshotReady() else { return nil }
        cmd.waitUntilCompleted()
        var d = Data(count: t.width * t.height * 4)
        d.withUnsafeMutableBytes { t.getBytes($0.baseAddress!, bytesPerRow: t.width * 4, from: MTLRegionMake2D(0, 0, t.width, t.height), mipmapLevel: 0) }
        return CGImage(width: t.width, height: t.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: t.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                       provider: CGDataProvider(data: d as CFData)!, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
